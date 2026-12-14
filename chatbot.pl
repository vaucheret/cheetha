:- module(chatbot, [start_server/2, iniciar_chat/1]).

:- use_module(library(http/http_server)).
:- use_module(library(http/http_client)).
:- use_module(library(http/http_json)).
:- use_module(library(lists)).
:- use_module(tramite_json).
:- use_module(gramatica).
:- use_module(nlu).
:- use_module(persistencia).
:- use_module(readenv, [load_dot_env/1]).
:- use_module(library(json)).
:- use_module(library(apply), [maplist/3, include/3]).
:- use_module(library(listing), [portray_clause/2]).
:- use_module(library(readutil), [read_line_to_string/2]).
:- use_module(library(uuid), [uuid/1]).
:- use_module(library(date), [parse_time/2]).
:- use_module(library(url)).
:- use_module(library(prolog_stack)).
:- use_module(observabilidad).



:- dynamic current_provider/1.

:- dynamic pregunta_cache/4.

% Seams de test: en produccion no tienen clausulas.  Los tests los usan para
% interceptar el transporte HTTP del LLM y la exportacion a Kafka sin red.
:- dynamic llm_transporte_hook/4.
:- multifile llm_transporte_hook/4.
:- dynamic exportar_tramite_hook/5.
:- multifile exportar_tramite_hook/5.
% Seam para tests de concurrencia: en produccion no tiene clausulas.
:- dynamic dialogo_test_hook/1.
:- multifile dialogo_test_hook/1.

% Fallas recientes del LLM por proveedor (circuit breaker, fase 2.2).
:- dynamic llm_falla/2.

:- discontiguous procesar_fase/4.



% Configuración de proveedores LLM
% provider_data(ProviderName, ModelName, EnvVarForKey, ApiUrl).
% gpt-5-mini se retiró el 2026-12-11.  gpt-6-luna es el más barato y rápido;
% si la calidad conversacional no alcanza, usar gpt-6.1-terra (reemplazo
% oficial de gpt-5-mini, ~10x más caro).

provider_data(mock, "mock", 'MOCK_API_KEY', 'http://127.0.0.1:9/mock').
provider_data(ollamalocal, "gemma4:latest", 'OLLAMA_API_KEY', 'http://localhost:11434/v1/chat/completions').
provider_data(gpt4all, "Meta-Llama-3-8B-Instruct.Q4_0.gguf", 'GPT4ALL_API_KEY', 'http://localhost:4891/v1/chat/completions').
provider_data(openai, "gpt-6-luna", 'OPENAI_API_KEY', 'https://api.openai.com/v1/chat/completions').   % alternativa: "gpt-6.1-terra"
provider_data(deepseek, "deepseek/deepseek-v4.1-flash", 'OPENROUTER_API_KEY', 'https://openrouter.ai/api/v1/chat/completions').
provider_data(gemini, "google/gemini-2.5-flash-lite", 'OPENROUTER_API_KEY', 'https://openrouter.ai/api/v1/chat/completions').
provider_data(groq, "openai/gpt-oss-20b", 'GROQ_API_KEY', 'https://api.groq.com/openai/v1/chat/completions').
% anthropic: la Messages API usa otro formato (x-api-key, /v1/messages) y no es
% compatible con call_llm/3; requiere un adaptador propio.

set_provider(Provider) :-   % openai , deepseek , gemini or groq
    retractall(current_provider(_)),
    assertz(current_provider(Provider)).

:- meta_predicate con_catalogo(0).

actualizar_listado_de_tramites :-
    con_catalogo(actualizar_listado_de_tramites_sin_lock).

actualizar_listado_de_tramites_sin_lock :-
    retractall(tramite_json:tramite_codigo_nombre_descripcion_motor(_, _, _, _)),
    retractall(tramite_json:flujo_tramite_codigo_pasos(_, _)),
    cargar_tramite_desde_ril,
    cargar_tramites_from_url2,
    cargar_tramites.

%!  con_catalogo(:Goal) is semidet.
%
%   Serializa las actualizaciones del catalogo (Accion 5 de Kafka).  No usa
%   el mutex de usuario: el catalogo es global.
con_catalogo(Goal) :-
    with_mutex(chita_catalogo, Goal).

%!  con_usuario(+UserID, :Goal) is semidet.
%
%   Serializa los turnos de un mismo usuario con un pool fijo de 64 mutexes.
%   library(persistency) solo garantiza atomicidad por operacion: las
%   secuencias leer-decidir-escribir de un turno necesitan este lock.
%   Dos usuarios distintos pueden compartir mutex; eso solo serializa turnos
%   independientes de vez en cuando.
:- meta_predicate con_usuario(+, 0).
con_usuario(UserID, Goal) :-
    term_hash(UserID, Hash),
    Indice is Hash mod 64,
    atomic_list_concat([chita_usuario, Indice], '_', Mutex),
    with_mutex(Mutex, Goal).

start_server(Provider, Port) :-
    set_provider(Provider),
    load_dot_env('.env'),
    cargar_tramite_desde_ril,
    cargar_tramites_from_url2,
    cargar_tramites,
    cargar_preguntas_cache,
    init_db,
    http_server(http_dispatch, [port(Port), workers(6)]).


iniciar_chat(Provider) :-
    set_provider(Provider),
    load_dot_env('.env'),
    cargar_tramite_desde_ril,
    cargar_tramites_from_url2,
    cargar_tramites,
    cargar_preguntas_cache,
    init_db,
    chat_loop.



% ——————————————————————————————————————
% LOOP
% ——————————————————————————————————————


:- http_handler(root(chat), handle_chat, [method(post)]).
:- http_handler(root(chat_a2a), handle_chat_a2a, [method(post)]).
:- http_handler(root(notificacion_tramite), handle_notificacion, [method(post)]).
:- http_handler(root(identificacion_usuario), handle_identificacion, [method(post)]).
:- http_handler(root(metricas), handle_metricas, [method(get)]).
:- http_handler('/.well-known/agent.json', handle_agent_card, []).

%!  handle_metricas(+Request) is det.
%
%   Opt-in: sin CHITA_METRICAS=1 responde 404 para no exponer el snapshot
%   por ngrok.  El handler se registra siempre para que habilitarlo sea solo
%   cuestion de reiniciar con la variable seteada.
handle_metricas(_Request) :-
    (   observabilidad:habilitadas
    ->  observabilidad:metricas(Snapshot),
        reply_json_dict(Snapshot, [encoding(utf8)])
    ;   reply_json_dict(_{status:"error", message:"Métricas deshabilitadas"},
                        [status(404), encoding(utf8)])
    ).

handle_agent_card(_Request) :-
    reply_json_dict(_{
                        agent_id: "chita-chatbot-tramites-ar",
                        name: "Asistente de Trámites",
                        description: "Agente conversacional que guía trámites administrativos paso a paso, mantiene estado y permite pausar y reanudar trámites.",
                        protocol: "a2a",
                        version: "1.0.0",
                        language: "es",
                        stateful: true,
                        session_key: "user_id",
                        capabilities: [
                            "buscar_tramite",
                            "iniciar_tramite",
                            "confirmar_tramite",
                            "elegir_modo_tramite",
                            "ejecutar_tramite",
                            "pausar_tramite",
                            "reanudar_tramite",
                            "cancelar_tramite"
                                      ],
                        endpoints: _{
                            chat: _{
                                method: "POST",
                                path: "/chat",
                                input_schema: _{
                                    message: _{
                                        user_id: "string",
                                        text: "string"
                                }
                            },
                                output_schema: _{
                                    respuesta: "string"
                            }
                        }
                    },
                        auth: _{ type: "none" }
    }, [encoding(utf8)]).



% ——————————————————————————————————————
% Entrada HTTP defensiva
% ——————————————————————————————————————

%!  leer_json_request(+Request, -Dict) is semidet.
%
%   Lee el cuerpo JSON y exige que sea un objeto.  Un cuerpo mal formado o
%   que no sea un objeto falla sin propagar la excepcion, para que el handler
%   responda 400 en vez de cortar el worker HTTP.
leer_json_request(Request, Dict) :-
    catch(http_read_json_dict(Request, Dict0), _, fail),
    is_dict(Dict0),
    Dict = Dict0.

%!  texto_http(+Valor, -Texto) is semidet.
texto_http(Valor, Texto) :-
    Valor \== null,
    (   string(Valor)
    ->  Texto = Valor
    ;   atom(Valor)
    ->  atom_string(Valor, Texto)
    ).

%!  campo_texto(+Dict, +Clave, -Texto) is det.
%
%   Lectura tolerante: clave ausente, null o de otro tipo devuelve "".
campo_texto(Dict, Clave, Texto) :-
    (   catch(json_get_case(Dict, Clave, Valor), _, fail),
        texto_http(Valor, Texto0)
    ->  Texto = Texto0
    ;   Texto = ""
    ).

%!  campo_crudo(+Dict, +Clave, +Default, -Valor) is det.
campo_crudo(Dict, Clave, Default, Valor) :-
    (   catch(json_get_case(Dict, Clave, Valor0), _, fail)
    ->  Valor = Valor0
    ;   Valor = Default
    ).

%!  boolean_http(+Valor, -Booleano) is semidet.
boolean_http(true, true).
boolean_http(false, false).
boolean_http("true", true).
boolean_http("false", false).

json_booleano(Dict, Clave, Booleano) :-
    catch(json_get_case(Dict, Clave, Valor), _, fail),
    boolean_http(Valor, Booleano).

%!  a_entero(+Valor, -Entero) is semidet.
a_entero(Valor, Entero) :-
    (   integer(Valor)
    ->  Entero = Valor
    ;   atom(Valor)
    ->  catch(atom_number(Valor, Entero), _, fail)
    ;   string(Valor)
    ->  catch(number_string(Entero, Valor), _, fail)
    ).

validar_mensaje(Request, UserID, Text) :-
    leer_json_request(Request, In),
    validar_mensaje_dict(In, UserID, Text).

validar_mensaje_dict(In, UserID, Text) :-
    catch(get_dict(message, In, Mensaje), _, fail),
    is_dict(Mensaje),
    catch(get_dict(user_id, Mensaje, U0), _, fail),
    texto_http(U0, UserID),
    catch(get_dict(text, Mensaje, T0), _, fail),
    texto_http(T0, Text).

validar_mensaje_a2a(Request, UserID, Text, TaskID) :-
    leer_json_request(Request, In),
    validar_mensaje_dict(In, UserID, Text),
    campo_texto(In, task_id, TaskID).

validar_notificacion(Request, UserID, TramiteID, Resultado) :-
    leer_json_request(Request, In),
    campo_texto(In, user_id, UserID),
    campo_texto(In, tramite_id, TramiteID),
    catch(get_dict(resultado, In, Resultado0), _, fail),
    is_dict(Resultado0),
    Resultado = Resultado0.

validar_identificacion(Request, In, CredentialID) :-
    leer_json_request(Request, In),
    catch(json_get_case(In, credentialID, C0), _, fail),
    texto_http(C0, CredentialID).

reply_bad_request(Mensaje) :-
    reply_json_dict(_{ status:"error", message:Mensaje },
                    [status(400), encoding(utf8)]).

reply_internal_error(Mensaje) :-
    reply_json_dict(_{ status:"error", message:Mensaje },
                    [status(500), encoding(utf8)]).

%   Los errores internos se reportan sin UserID (PII).  El stack lo agrega
%   catch_with_backtrace/3 en dialogo_sin_lock/3.
reportar_error(Contexto, Error) :-
    observabilidad:inc_contador(errores_fase),
    observabilidad:log_error(Contexto, Error),
    format(user_output, "❌ Error en ~w~n", [Contexto]),
    catch(print_message(error, Error), _, true).

%!  registrar_decision(+Fase, +Fuente, +Accion) is det.
%!  registrar_decision(+Fase, +Fuente, +Accion, +Extra) is det.
%
%   Cuenta la fuente (dcg|llm|fallback) y emite una linea METRICA.  No
%   incluye datos del usuario.
registrar_decision(Fase, Fuente, Accion) :-
    registrar_decision(Fase, Fuente, Accion, _{}).

registrar_decision(Fase, Fuente, Accion, Extra) :-
    (   contador_decision(Fase, Fuente, Contador)
    ->  observabilidad:inc_contador(Contador)
    ;   true
    ),
    observabilidad:log_decision(Fase, Fuente, Accion, Extra).

% Las preguntas tienen contadores propios; el resto alimenta los del NLU.
contador_decision(pregunta, cache, cache_hit).
contador_decision(pregunta, plantilla, preguntas_plantilla).
contador_decision(Fase, dcg, nlu_dcg) :- Fase \== pregunta.
contador_decision(Fase, llm, nlu_llm) :- Fase \== pregunta.
contador_decision(Fase, fallback, nlu_fallback) :- Fase \== pregunta.


% ——————————————————————————————————————
% Callback de identificacion (DIDComm/Sovra)
% ——————————————————————————————————————

handle_identificacion(Request) :-
    (   validar_identificacion(Request, In, CredentialID)
    ->  catch(procesar_identificacion(In, CredentialID), Error,
              (   reportar_error("/identificacion_usuario", Error),
                  reply_internal_error("Error procesando la identificación")
              ))
    ;   reply_bad_request("Datos de identificación inválidos")
    ).

procesar_identificacion(In, CredentialID) :-
    (   retract_identificacion_pendiente(CredentialID, UserID)
    ->  continuar_identificacion(In, UserID)
    ;   format(user_output, "Aviso: callback sin identificacion pendiente: ~w~n", [CredentialID]),
        reply_json_dict(_{ status: "ok", message: "Sin identificacion pendiente para este credentialID" }, [encoding(utf8)])
    ).

continuar_identificacion(In, UserID) :-
    (   json_booleano(In, verificada, Verificada)
    ->  true
    ;   Verificada = false
    ),
    (   Verificada == true
    ->  campo_texto(In, token, Token),
        (   Token == ""
        ->  reply_bad_request("Identificación sin token")
        ;   campo_crudo(In, vencimiento, "", Vencimiento),
            con_usuario(UserID,
                        continuar_identificacion_lock(UserID, Token, Vencimiento, Accion)),
            ejecutar_accion_identificacion(Accion, UserID)
        )
    ;   reply_json_dict(_{ status: "error", message: "Identificación fallida" }, [encoding(utf8)])
    ).

%!  continuar_identificacion_lock(+UserID, +Token, +Vencimiento, -Accion) is det.
%
%   Seccion critica: registra la credencial y decide si el tramite en espera
%   se reanuda o queda pendiente.  El envio al usuario queda fuera del mutex.
continuar_identificacion_lock(UserID, Token, Vencimiento, Accion) :-
    assert_usuario_identificado(UserID, Token, Vencimiento),
    (   retract_tramite_en_espera(UserID, CodigoTramite, TramiteID, Contexto)
    ->  catch(continuar_identificacion_espera(UserID, CodigoTramite, TramiteID, Contexto, Accion),
              Error,
              (   catch(assert_tramite_en_espera(UserID, CodigoTramite, TramiteID, Contexto), _, true),
                  throw(Error)
              ))
    ;   Accion = registrada
    ).

continuar_identificacion_espera(UserID, CodigoTramite, TramiteID, Contexto, Accion) :-
    ContextoAuth = Contexto.put(auth_required, true),
    tramite_codigo_nombre_descripcion_motor(CodigoTramite, Nombre, _, DictMotor),
    flujo_tramite_codigo_pasos(DictMotor.codigochita, Pasos),
    (   estado(UserID, _, _, _)
    ->  assert_tramite_pendiente(UserID, TramiteID, ContextoAuth, Pasos),
        Accion = en_pausa(ContextoAuth)
    ;   ejecutar_tramite(UserID, ContextoAuth, Pasos,
                         "Identificación exitosa. Retomando tu trámite pendiente. «~w». ~s",
                         Nombre, Mensaje),
        (   Pasos == []
        ->  Estado = "working"
        ;   Estado = "input-required"
        ),
        Accion = ejecutar(ContextoAuth, Mensaje, Estado)
    ).

ejecutar_accion_identificacion(registrada, _UserID) :-
    reply_json_dict(_{ status: "ok", message: "Identificación registrada; sin trámite pendiente para retomar" }, [encoding(utf8)]).
ejecutar_accion_identificacion(en_pausa(Contexto), UserID) :-
    enviar_resultado(UserID, Contexto,
                     "Trámite en pausa. Escribí «continuar» para retomarlo.",
                     "input-required", null),
    reply_json_dict(_{ status: "ok", message: "Identificación exitosa" }, [encoding(utf8)]).
ejecutar_accion_identificacion(ejecutar(Contexto, Mensaje, Estado), UserID) :-
    enviar_resultado(UserID, Contexto, Mensaje, Estado, null),
    reply_json_dict(_{ status: "ok", message: "Identificación exitosa" }, [encoding(utf8)]).


% ——————————————————————————————————————
% Notificaciones asincronicas (Kafka/DIDComm)
% ——————————————————————————————————————

handle_notificacion(Request) :-
    (   validar_notificacion(Request, UserID, TramiteID, Mensaje)
    ->  catch(procesar_notificacion(UserID, TramiteID, Mensaje, Resultado), Error,
              (   reportar_error("/notificacion_tramite", Error),
                  Resultado = error("Error procesando la notificación")
              )),
        responder_notificacion(Resultado, UserID)
    ;   reply_bad_request("Notificación inválida")
    ).

%!  procesar_notificacion(+UserID, +TramiteID, +Mensaje, -Resultado) is det.
%
%   Decide el efecto de una notificacion sin enviar nada al usuario.  Las
%   acciones 1/2/4 se serializan con el mutex del usuario; la 5 actualiza el
%   catalogo con el mutex global.
procesar_notificacion(UserID, TramiteID, Mensaje, Resultado) :-
    (   accion_notificacion(Mensaje, Accion)
    ->  procesar_notificacion_accion(UserID, TramiteID, Mensaje, Accion, Resultado)
    ;   Resultado = accion_invalida
    ).

procesar_notificacion_accion(_UserID, _TramiteID, _Mensaje, 5, Resultado) :-
    !,
    (   catch(con_catalogo(actualizar_listado_de_tramites), Error,
              (   reportar_error("catalogo", Error),
                  fail
              ))
    ->  Resultado = ok
    ;   Resultado = error("No se pudo actualizar el catálogo")
    ).
procesar_notificacion_accion(UserID, TramiteID, _Mensaje, _Accion, incompleta) :-
    (   UserID == ""
    ;   TramiteID == ""
    ),
    !.
procesar_notificacion_accion(UserID, TramiteID, Mensaje, Accion, Resultado) :-
    atom_string(TramiteIDA, TramiteID),
    con_usuario(UserID,
                procesar_notificacion_usuario(UserID, TramiteIDA, Mensaje, Accion, Resultado)).

accion_notificacion(Mensaje, Accion) :-
    campo_crudo(Mensaje, accion, none, Valor),
    Valor \== none,
    a_entero(Valor, Accion).

%!  procesar_notificacion_usuario(+UserID, +TramiteIDA, +Mensaje, +Accion, -Resultado) is det.
%
%   Bajo el mutex del usuario: retira el tramite en espera y aplica la accion.
%   Si la accion lanza una excepcion, el tramite vuelve a quedar en espera
%   para que un reintento del motor no lo pierda.
procesar_notificacion_usuario(UserID, TramiteIDA, Mensaje, Accion, Resultado) :-
    (   memberchk(Accion, [1, 2, 4])
    ->  (   tramite_en_espera(UserID, Tramite, TramiteIDA, Contexto),
            retract_tramite_en_espera(UserID, Tramite, TramiteIDA, Contexto)
        ->  catch(procesar_accion_notificacion(UserID, Tramite, TramiteIDA, Contexto,
                                               Mensaje, Accion, Resultado0),
                  Error,
                  (   catch(assert_tramite_en_espera(UserID, Tramite, TramiteIDA, Contexto), _, true),
                      throw(Error)
                  )),
            Resultado = Resultado0
        ;   Resultado = sin_tramite
        )
    ;   Resultado = accion_desconocida(Accion)
    ).

procesar_accion_notificacion(UserID, Tramite, TramiteIDA, Contexto, Mensaje, 1, Resultado) :-
    !,
    contexto_notificacion(TramiteIDA, Mensaje, Contexto, ContextoNuevo),
    campo_crudo(Mensaje, 'VariablesPedidas', [], VariablesPedidas),
    cargar_variables_tramite_en_espera(VariablesPedidas, Pasos),
    (   estado(UserID, _, _, _)
    ->  guardar_pendiente(UserID, ContextoNuevo, Pasos),
        Resultado = en_pausa(ContextoNuevo)
    ;   tramite_codigo_nombre_descripcion_motor(Tramite, Nombre, _, _),
        ejecutar_tramite(UserID, ContextoNuevo, Pasos,
                         "Hola, para continuar con el tramite «~w», necesitamos mas información. ~s",
                         Nombre, Texto),
        Resultado = enviar(ContextoNuevo, Texto, "completed", null)
    ).
procesar_accion_notificacion(_UserID, Tramite, _TramiteIDA, Contexto, Mensaje, 2, Resultado) :-
    !,
    campo_texto(Mensaje, link, Link),
    format(string(Texto),
           "Hola, para completar el tramite «~w», necesitamos que te dirijas al siguiente link  ~s",
           [Tramite, Link]),
    Resultado = enviar(Contexto, Texto, "completed", null).
procesar_accion_notificacion(_UserID, _Tramite, _TramiteIDA, Contexto, Mensaje, 4, Resultado) :-
    !,
    resultado_motor(Mensaje, Texto, Artifacto),
    Resultado = enviar(Contexto, Texto, "completed", Artifacto).
procesar_accion_notificacion(_UserID, _Tramite, _TramiteIDA, _Contexto, _Mensaje, Accion,
                             accion_desconocida(Accion)).

contexto_notificacion(TramiteIDA, Mensaje, Contexto, ContextoNuevo) :-
    campo_crudo(Mensaje, 'TopicoKafkaEE', "", TopicoEE),
    campo_crudo(Mensaje, 'URLKafkaEE', "", URLEE),
    campo_crudo(Mensaje, 'TopicoKafkaMotor', "", TopicoMotor),
    campo_crudo(Mensaje, 'URLKafkaMotor', "", URLMotor),
    campo_crudo(Mensaje, 'InstanciaTramite', -1, Instancia),
    campo_crudo(Mensaje, 'InstanciaStep', -1, InstanciaStep),
    campo_crudo(Mensaje, 'CodigoStep', -1, CodigoStep),
    campo_crudo(Mensaje, accion, -1, Accion),
    ContextoNuevo = Contexto.put(topic, TopicoEE)
                            .put(tramiteid, TramiteIDA)
                            .put(url, URLEE)
                            .put(topicomotor, TopicoMotor)
                            .put(urlmotor, URLMotor)
                            .put(instanciatramite, Instancia)
                            .put(instanciastep, InstanciaStep)
                            .put(codigostep, CodigoStep)
                            .put(accion, Accion).

resultado_motor(Mensaje, Texto, Artifacto) :-
    (   campo_texto(Mensaje, excepcion, Excepcion),
        Excepcion \== ""
    ->  format(string(Texto), "⚠ Ocurrió un error en el trámite: ~s", [Excepcion]),
        Artifacto = null
    ;   campo_crudo(Mensaje, variables, [], Respuestas0),
        (   is_list(Respuestas0)
        ->  include(is_dict, Respuestas0, Respuestas),
            maplist(mensajecontenido, Respuestas, Strings),
            atomics_to_string(Strings, Texto0),
            (   include(variable_con_contenido, Respuestas, Validas),
                Validas \= []
            ->  maplist(variable_a_part, Validas, Partes),
                Artifacto = _{name:"Resultado del trámite", parts:Partes}
            ;   Artifacto = null
            ),
            (   Texto0 == ""
            ->  Texto = "El trámite terminó correctamente."
            ;   Texto = Texto0
            )
        ;   Texto = "El trámite terminó, pero la respuesta del motor vino incompleta.",
            Artifacto = null
        )
    ).

responder_notificacion(ok, _UserID) :-
    reply_json_dict(_{ status: "ok" }, [encoding(utf8)]).
responder_notificacion(incompleta, _UserID) :-
    reply_bad_request("Notificación sin user_id o tramite_id").
responder_notificacion(accion_invalida, _UserID) :-
    reply_bad_request("Notificación sin Acción válida").
responder_notificacion(accion_desconocida(Accion), _UserID) :-
    format(user_output, "Aviso: acción de notificación no soportada: ~w~n", [Accion]),
    reply_json_dict(_{ status: "ok", message: "Acción no soportada" }, [encoding(utf8)]).
responder_notificacion(sin_tramite, _UserID) :-
    reply_json_dict(_{ status: "error", message: "Trámite no encontrado" }, [encoding(utf8)]).
responder_notificacion(error(Mensaje), _UserID) :-
    reply_internal_error(Mensaje).
responder_notificacion(en_pausa(Contexto), UserID) :-
    enviar_resultado(UserID, Contexto,
                     "Trámite en pausa. Escribí «continuar» para retomarlo.",
                     "input-required", null),
    reply_json_dict(_{ status: "ok" }, [encoding(utf8)]).
responder_notificacion(enviar(Contexto, Texto, Estado, Artifacto), UserID) :-
    enviar_resultado(UserID, Contexto, Texto, Estado, Artifacto),
    reply_json_dict(_{ status: "ok" }, [encoding(utf8)]).

mensajecontenido(M, S) :-
    campo_texto(M, 'Mensaje', Mensaje),
    campo_texto(M, 'Contenido', Contenido),
    format(string(S), "~w descargar de  ~w ~n", [Mensaje, Contenido]).

variable_con_contenido(M) :-
    is_dict(M),
    campo_texto(M, 'Contenido', C),
    C \== "".

variable_a_part(M, P) :-
    campo_texto(M, 'Contenido', C),
    C \== "",
    campo_texto(M, 'Nombre', N),
    (   N == "" -> Nombre = "resultado" ; Nombre = N   ),
    mimetype_por_extension(C, Mime),
    P = _{kind:"file", name:Nombre, file:_{uri:C, mimeType:Mime}}.

mimetype_por_extension(URI, Mime) :-
    atom_string(URI, A),
    downcase_atom(A, L),
    (   string_concat(_, ".pdf", L) -> Mime = "application/pdf"
    ;   string_concat(_, ".svg", L) -> Mime = "image/svg+xml"
    ;   string_concat(_, ".png", L) -> Mime = "image/png"
    ;   string_concat(_, ".jpg", L) -> Mime = "image/jpeg"
    ;   string_concat(_, ".jpeg", L) -> Mime = "image/jpeg"
    ;   Mime = "application/octet-stream"
    ).


% --- Canal de salida bifurcado por Contexto.canal ---
% whatsapp (default, retrocompatible): POST FLASKURL/enviar_mensaje
% a2a: POST A2A_BRIDGE_URL/internal/update_task

% enviar_mensaje_usuario(UserID, Texto) :-
%     enviar_resultado(UserID, _{canal:whatsapp}, Texto, "input-required", null).

enviar_resultado(UserID, Contexto, Texto, Estado, Artifact) :-
    (   Contexto.get(canal) == a2a ->
            enviar_resultado_a2a(Contexto, Texto, Estado, Artifact)
    ;   enviar_mensaje_whatsapp(UserID, Texto)
    ).

enviar_mensaje_whatsapp(UserID, Texto) :-
    getenv('FLASKURL', FlaskURLLocal),
    atom_concat(FlaskURLLocal, '/enviar_mensaje', PrologURL),
    catch(
        http_post(
            PrologURL,
            json(_{ user_id: UserID, texto: Texto }),
            _,
            [ request_header('Content-Type'='application/json'),
              timeout(5)
            ]
        ),
        E, %%%%%%% log %%%%%%%%
        format(user_output, "❌ Error enviando mensaje a usuario ~w: ~w~n", [UserID, E])
        %%%%%%% log %%%%%%%%
    ).

enviar_resultado_a2a(Contexto, Texto, Estado, Artifact) :-
    (   getenv('A2A_BRIDGE_URL', BridgeURL) -> true ; BridgeURL = 'http://localhost:8001'   ),
    atom_concat(BridgeURL, '/internal/update_task', Endpoint),
    TaskID = Contexto.get(task_id_a2a),
    (   Artifact == null -> ArtifactDict = null ; ArtifactDict = Artifact   ),
    catch(
        http_post(
            Endpoint,
            json(_{ task_id: TaskID, estado: Estado, texto: Texto, artifact: ArtifactDict }),
            _,
            [ request_header('Content-Type'='application/json'),
              timeout(5)
            ]
        ),
        E, format(user_output, "❌ Error enviando update A2A task ~w: ~w~n", [TaskID, E])
    ).



handle_chat(Request) :-
    (   validar_mensaje(Request, UserID, Text)
    ->  string_lower(Text, TextLower),
        format(user_output, "pregunta ~s~n", [TextLower]),
        catch(
            (   dialogo(UserID, TextLower, Respuesta0)
            ->  Respuesta = Respuesta0
            ;   Respuesta = "Lo siento, no pude procesar tu mensaje. ¿Podés repetirlo?"
            ),
            Error,
            (   reportar_error("/chat", Error),
                Respuesta = "Lo siento, hubo un problema interno. ¿Podés repetir tu mensaje?"
            )
        ),
        format(string(RS), "~w", [Respuesta]),
        format(user_output, "responde ~s~n", [RS]),
        set_stream(user_output, encoding(utf8)),
        reply_json_dict(_{ respuesta:RS }, [encoding(utf8)])
    ;   reply_bad_request("Mensaje inválido: se esperaba {message:{user_id,text}}")
    ).


% --- Endpoint A2A: el bridge A2A llama acá con {message:{user_id,text}, task_id, context_id} ---
% Devuelve {respuesta, estado, artifact?} donde estado ∈
%   input-required | working | completed | auth-required | canceled
% Marca la sesión con canal:a2a y task_id_a2a para que los push asíncronos
% (handle_notificacion/handle_identificacion) vayan al bridge A2A.

handle_chat_a2a(Request) :-
    (   validar_mensaje_a2a(Request, UserID, Text, TaskID)
    ->  string_lower(Text, TextLower),
        format(user_output, "[A2A] pregunta ~s task=~w~n", [TextLower, TaskID]),
        CtxInicial = _{historia:[], canal:a2a, task_id_a2a:TaskID},
        catch(con_usuario(UserID, turno_a2a(UserID, TextLower, TaskID, Respuesta0, Ctx0)),
              Error,
              (   reportar_error("/chat_a2a", Error),
                  Respuesta0 = "Error interno en el diálogo",
                  Ctx0 = CtxInicial
              )),
        (   var(Respuesta0)
        ->  Respuesta = "No pude procesar tu mensaje.",
            Ctx = CtxInicial
        ;   Respuesta = Respuesta0,
            (   var(Ctx0) -> Ctx = CtxInicial ; Ctx = Ctx0 )
        ),
        format(string(RS), "~w", [Respuesta]),
        estado_respuesta_a2a(UserID, Respuesta, Ctx, EstadoA2A, Artifact),
        format(user_output, "[A2A] responde ~s estado=~w~n", [RS, EstadoA2A]),
        set_stream(user_output, encoding(utf8)),
        (   Artifact == null ->
                reply_json_dict(_{ respuesta:RS, estado:EstadoA2A }, [encoding(utf8)])
        ;   reply_json_dict(_{ respuesta:RS, estado:EstadoA2A, artifact:Artifact }, [encoding(utf8)])
        )
    ;   reply_bad_request("Mensaje inválido: se esperaba {message:{user_id,text}}")
    ).

%!  turno_a2a(+UserID, +Text, +TaskID, -Respuesta, -Ctx0) is det.
%
%   Bajo el mutex del usuario: marca el contexto como A2A y procesa el turno.
%   El contexto previo se devuelve para mapear el TaskState.
turno_a2a(UserID, Text, TaskID, Respuesta, Ctx0) :-
    preparar_contexto_a2a(UserID, TaskID, Ctx0),
    dialogo_sin_lock(UserID, Text, Respuesta).

preparar_contexto_a2a(UserID, TaskID, Ctx0) :-
    (   estado(UserID, Fase, CtxPrev, Pasos)
    ->  (   CtxPrev.get(canal) == a2a
        ->  Ctx0 = CtxPrev
        ;   Ctx0 = CtxPrev.put(canal, a2a).put(task_id_a2a, TaskID)
        ),
        retract_estado(UserID, Fase, CtxPrev, Pasos),
        assert_estado(UserID, Fase, Ctx0, Pasos)
    ;   Ctx0 = _{historia:[], canal:a2a, task_id_a2a:TaskID},
        assert_estado(UserID, buscar_tramite, Ctx0, [])
    ).

%!  estado_respuesta_a2a(+UserID, +Respuesta, +Ctx0, -Estado, -Artifact) is det.
%
%   Traduce el resultado textual de un turno A2A al TaskState y al artifact
%   que espera el bridge.  Se extrajo de handle_chat_a2a/1 para poder testear
%   la despedida (canceled) y los estados asincronicos sin HTTP.
estado_respuesta_a2a(UserID, Respuesta, Ctx0, Estado, Artifact) :-
    (   es_mensaje_despedida(Respuesta)
    ->  Estado = "canceled",
        Artifact = null
    ;   (   estado(UserID, FaseFinal, CtxFinal, _)
        ->  true
        ;   FaseFinal = buscar_tramite,
            CtxFinal = Ctx0
        ),
        estado_a2a(FaseFinal, CtxFinal, Estado0, Artifact0),
        (   tramite_en_espera(UserID, _, _, CtxEspera),
            get_dict(deep_link_verificacion, CtxEspera, DeepLink)
        ->  Estado = "auth-required",
            Artifact = _{name:"identificacion-qr",
                         parts:[ _{kind:"text",
                                   text:"Escaneá este QR con la app de identidad para verificarte"},
                                 _{kind:"file", file:_{uri:DeepLink, mimeType:"text/uri-list"}} ]}
        ;   tramite_en_espera(UserID, _, _, CtxEsperaAuth),
            get_dict(auth_required, CtxEsperaAuth, true)
        ->  Estado = "auth-required",
            Artifact = null
        ;   Estado = Estado0,
            Artifact = Artifact0
        )
    ).

% Mapeo fase Chita → TaskState A2A
%   buscar/confirmar/ejecutar pidiendo dato → input-required
%   tramite_en_espera (exportado a Kafka)    → working
%   auth_required en contexto                → auth-required
estado_a2a(_, Ctx, "auth-required", null) :-
    Ctx.get(auth_required) == true, !.

estado_a2a(_, Ctx, "working", null) :-
    tramite_en_espera(_, _, _, Ctx), !.

estado_a2a(ejecutar_tramite, _, "input-required", null) :- !.
estado_a2a(elegir_modo_tramite, _, "input-required", null) :- !.
estado_a2a(confirmar_tramite, _, "input-required", null) :- !.
estado_a2a(confirmar_continuar_tramite, _, "input-required", null) :- !.
estado_a2a(buscar_tramite, _, "input-required", null) :- !.
estado_a2a(_, _, "input-required", null).

chat_loop :-
    prompt(you),
    read_line_to_string(user_input, Line),
    string_lower(Line, TextLower),
    dialogo("toplevel", TextLower, R),
    prompt(me),
    writeln(R),
    chat_loop.



% ——————————————————————————————————————
% NUEVO DIALOGO con  fases
% ——————————————————————————————————————

dialogo(UserID, Line, Respuesta) :-
    observabilidad:inc_contador(turnos),
    con_usuario(UserID, dialogo_sin_lock(UserID, Line, Respuesta)).

%!  dialogo_sin_lock(+UserID, +Line, -Respuesta) is det.
%
%   Cuerpo del turno, siempre invocado con el mutex del usuario tomado.
%   dialogo_test_hook/1 (sin clausulas en produccion) permite a los tests
%   forzar un interleaving justo despues de leer el estado.
dialogo_sin_lock(UserID, Line, Respuesta) :-
    estado(UserID, Fase, Contexto, Pasos), !,
    ignore(dialogo_test_hook(UserID)),
    (   es_despedida(Line)
    ->  registrar_decision(despedida, dcg, despedida),
        finalizar_conversacion(UserID, Respuesta)
    ;   catch_with_backtrace(
            (   procesar_fase(UserID, Fase, Line, Respuesta0)
            ->  Respuesta = Respuesta0
            ;   restaurar_estado_si_falta(UserID, Fase, Contexto, Pasos),
                Respuesta = "Lo siento, hubo un problema interno. ¿Podés repetir tu mensaje?"
            ),
            Error,
            (   reportar_error(fase(Fase), Error),
                restaurar_estado_si_falta(UserID, Fase, Contexto, Pasos),
                Respuesta = "Lo siento, hubo un problema interno. ¿Podés repetir tu mensaje?"
            )
        )
    ).

% ——————————————————————————————————————
% FALLBACK: Si no hay estado aún
% ——————————————————————————————————————

dialogo_sin_lock(UserID, Line, Respuesta) :-
    Contexto = _{historia: []},
    assert_estado(UserID, buscar_tramite, Contexto, []),
    dialogo_sin_lock(UserID, Line, Respuesta).

% Si una fase falla antes de dejar un estado nuevo, restauramos el de entrada.
% No se restaura si ya hay un estado nuevo o un tramite en espera (ese hecho
% conserva el contexto y los datos del tramite).
restaurar_estado_si_falta(UserID, Fase, Contexto, Pasos) :-
    (   estado(UserID, _, _, _)
    ->  true
    ;   tramite_en_espera(UserID, _, _, _)
    ->  true
    ;   assert_estado(UserID, Fase, Contexto, Pasos)
    ).


% Mensaje canonico de despedida.  Se usa para que el proxy A2A pueda
% mapear la despedida a TaskState "canceled" sin depender de la fase.
mensaje_despedida("Gracias por usar el asistente. ¡Hasta luego!").

es_mensaje_despedida(Texto) :-
    mensaje_despedida(Canonico),
    (   string(Texto) -> Texto == Canonico
    ;   atom(Texto) -> atom_string(Texto, Canonico)
    ;   fail
    ).

%!  finalizar_conversacion(+UserID, -Respuesta) is det.
%
%   Cierra la conversacion.  Si el usuario estaba completando un tramite,
%   guarda el progreso como pendiente para poder retomarlo despues.
finalizar_conversacion(UserID, Respuesta) :-
    mensaje_despedida(Respuesta),
    conservar_progreso(UserID),
    retractall_estado(UserID, _, _, _).

% Guarda el estado activo como pendiente, si la fase lo amerita.
conservar_progreso(UserID) :-
    catch(estado(UserID, Fase, Contexto, Pasos), _, fail),
    fase_con_progreso(Fase),
    !,
    guardar_pendiente(UserID, Contexto, Pasos).
conservar_progreso(_).

fase_con_progreso(ejecutar_tramite).
fase_con_progreso(confirmar_continuar_tramite).

%!  guardar_pendiente(+UserID, +Contexto, +Pasos) is det.
%
%   Reemplaza el pendiente del mismo tramite_id para no duplicar hechos.
guardar_pendiente(UserID, Contexto, Pasos) :-
    (   catch(get_dict(tramiteid, Contexto, TramiteID), _, fail),
        TramiteID \== null
    ->  catch(retractall_tramite_pendiente(UserID, TramiteID, _, _), _, true),
        catch(assert_tramite_pendiente(UserID, TramiteID, Contexto, Pasos), Error,
              format(user_output, "❌ No se pudo guardar el pendiente de ~w: ~w~n",
                     [UserID, Error]))
    ;   format(user_output, "⚠️  Sin tramiteid, no se guarda pendiente para ~w~n", [UserID])
    ).

%!  volver_a_buscar(+UserID, +Historia, +Respuesta) is det.
%
%   Cierra el tramite en curso sin ejecutarlo y vuelve a la busqueda.
volver_a_buscar(UserID, Historia, Respuesta) :-
    historial_agregar(Historia, assistant-Respuesta, HistFinal),
    assert_estado(UserID, buscar_tramite, _{historia:HistFinal}, []).



% TODO: realizar phase de identificación de usuario antes de iniciar trámite
% TODO: manejar multiples tramites en paralelo por usuario


% ——————————————————————————————————————
% FASE 1: BUSCAR TRAMITE
% ——————————————————————————————————————

procesar_fase(UserID, buscar_tramite, Line, Respuesta) :-
    retract_estado(UserID, buscar_tramite, Contexto, _),
    historia_de_contexto(Contexto, Historia0),
    historial_agregar(Historia0, user-Line, Hist1),
    modo_nlu(Modo),
    (   Modo == llm
    ->  buscar_tramite_con_llm(UserID, Hist1, Respuesta)
    ;   (   catch(buscar_tramite_determinista(UserID, Line, Hist1, Contexto, Modo, Respuesta), Error,
                (   format(user_output, "❌ Error en búsqueda determinista para ~w: ~w~n", [UserID, Error]),
                    fail
                ))
        ->  true
        ;   responder_busqueda(UserID, Hist1, [],
                "No pude procesar eso. ¿Me contás de nuevo qué trámite querés hacer?",
                Respuesta)
        )
    ).

% Camino historico: el LLM ve el catalogo completo en cada turno.
buscar_tramite_con_llm(UserID, Hist1, Respuesta) :-
    pendientes_usuario(UserID, Pendientes),
    tramites_disponibles(Tramites),
    catch(resolver_intencion_llm(Hist1, Pendientes, Tramites, D0), Error,
          (   format(user_output, "❌ Error resolviendo intención para ~w: ~w~n", [UserID, Error]),
              D0 = _{accion:"error", tramite_id:null, tramite_nuevo:null,
                     respuesta:"Lo siento, no pude entender tu respuesta. ¿Podrías aclarar qué trámite te interesa?"}
          )),
    decision_accion(D0, Accion),
    (   catch(procesar_busqueda(UserID, Hist1, D0, Accion, Respuesta), Error2,
              (   format(user_output, "❌ Error procesando búsqueda para ~w: ~w~n", [UserID, Error2]),
                  fail
              ))
    ->  true
    ;   responder_busqueda(UserID, Hist1, [],
                           "No pude procesar eso. ¿Me contás de nuevo qué trámite querés hacer?", Respuesta)
    ).

% Camino hibrido: reglas primero, LLM solo si no hay candidato confiable.
buscar_tramite_determinista(UserID, Line, Hist1, Contexto, Modo, Respuesta) :-
    (   get_dict(candidatos, Contexto, Candidatos),
        is_list(Candidatos),
        Candidatos \== []
    ->  registrar_decision(buscar_tramite, dcg, candidatos_previos),
        (   acto_dialogo(Line, afirmacion),
            Candidatos = [Unico]
        ->  ejecutar_seleccion_candidato(UserID, Unico, Hist1, Respuesta)
        ;   acto_dialogo(Line, afirmacion)
        ->  preguntar_por_candidatos(UserID, Candidatos, Hist1, Respuesta)
        ;   resolver_candidato_previo(Line, Candidatos, Seleccion),
            (   Seleccion = ok(Candidato)
            ->  ejecutar_seleccion_candidato(UserID, Candidato, Hist1, Respuesta)
            ;   Seleccion = varios(CandidatosRestantes)
            ->  preguntar_por_candidatos(UserID, CandidatosRestantes, Hist1, Respuesta)
            ;   buscar_tramite_por_acto(UserID, Line, Hist1, Modo, Respuesta)
            )
        )
    ;   buscar_tramite_por_acto(UserID, Line, Hist1, Modo, Respuesta)
    ).

buscar_tramite_por_acto(UserID, Line, Hist1, Modo, Respuesta) :-
    acto_dialogo(Line, Acto),
    (   Acto \== ninguno
    ->  registrar_decision(buscar_tramite, dcg, Acto)
    ;   true
    ),
    (   Acto == despedida
    ->  finalizar_conversacion(UserID, Respuesta)
    ;   Acto == saludo
    ->  responder_busqueda(UserID, Hist1, [],
            "¡Hola! Soy Chita, tu asistente de trámites. Contame qué trámite querés realizar.", Respuesta)
    ;   Acto == ayuda
    ->  responder_busqueda(UserID, Hist1, [],
            "Puedo ayudarte a iniciar un trámite, continuar uno pendiente o consultar su estado. Por ejemplo: «licencia de conducir», «certificado de nacimiento» o «continuar».", Respuesta)
    ;   Acto == afirmacion
    ->  responder_busqueda(UserID, Hist1, [],
            "¿Qué trámite querés realizar?", Respuesta)
    ;   Acto == negacion
    ->  responder_busqueda(UserID, Hist1, [],
            "De acuerdo. ¿Qué trámite querés realizar?", Respuesta)
    ;   Acto == pausa
    ->  responder_busqueda(UserID, Hist1, [],
            "Cuando quieras seguimos. ¿Qué trámite querés realizar?", Respuesta)
    ;   Acto == cancelacion
    ->  responder_busqueda(UserID, Hist1, [],
            "De acuerdo. ¿Qué trámite querés realizar?", Respuesta)
    ;   Acto == ambiguo
    ->  responder_busqueda(UserID, Hist1, [],
            "No te entendí. ¿Qué trámite querés realizar?", Respuesta)
    ;   Acto == reanudacion
    ->  retomar_pendientes(UserID, Hist1, Respuesta)
    ;   buscar_tramite_por_nombre(UserID, Line, Hist1, Modo, Respuesta)
    ).

buscar_tramite_por_nombre(UserID, Line, Hist1, Modo, Respuesta) :-
    (   intentar_retomar_por_nombre(UserID, Line, Hist1, Respuesta)
    ->  true
    ;   candidatos_tramite(Line, Resultado),
        (   Resultado = unico(Candidato)
        ->  registrar_decision(buscar_tramite, dcg, iniciar_nuevo),
            confirmar_tramite_candidato(UserID, Candidato, Hist1, Respuesta)
        ;   Resultado = varios(Candidatos)
        ->  registrar_decision(buscar_tramite, dcg, preguntar),
            preguntar_por_candidatos(UserID, Candidatos, Hist1, Respuesta)
        ;   Modo == hybrid
        ->  buscar_tramite_con_shortlist(UserID, Line, Hist1, Respuesta)
        ;   registrar_decision(buscar_tramite, fallback, sin_match),
            responder_busqueda(UserID, Hist1, [],
                "No encontré ese trámite. ¿Me lo describís de otra forma o me decís el nombre completo?", Respuesta)
        )
    ).

% Solo se prioriza un pendiente si el nombre coincide claramente.
intentar_retomar_por_nombre(UserID, Line, Hist1, Respuesta) :-
    pendientes_candidatos(UserID, Pendientes),
    Pendientes \== [],
    candidatos_en_catalogo(Line, Pendientes, Resultado),
    Resultado = unico(Candidato),
    Candidato.puntaje >= 85,
    !,
    registrar_decision(buscar_tramite, dcg, retomar_pendiente),
    retomar_pendiente_candidato(UserID, Candidato, Hist1, Respuesta).

% Fallback hibrido: LLM con pocos candidatos y el historial reciente.
buscar_tramite_con_shortlist(UserID, Line, Hist1, Respuesta) :-
    shortlist_tramites(Line, 8, Shortlist),
    (   lista_candidatos_json(Shortlist, Tramites)
    ->  true
    ;   Tramites = "{}"
    ),
    pendientes_usuario(UserID, Pendientes),
    catch(resolver_intencion_llm(Hist1, Pendientes, Tramites, D0), Error,
          (   format(user_output, "❌ Error resolviendo búsqueda con shortlist para ~w: ~w~n", [UserID, Error]),
              D0 = _{accion:"preguntar", tramite_id:null, tramite_nuevo:null,
                     respuesta:"No encontré ese trámite. ¿Me lo describís de otra forma?"}
          )),
    decision_accion(D0, Accion),
    (   catch(procesar_busqueda(UserID, Hist1, D0, Accion, Respuesta), Error2,
              (   format(user_output, "❌ Error procesando búsqueda con shortlist para ~w: ~w~n", [UserID, Error2]),
                  fail
              ))
    ->  true
    ;   responder_busqueda(UserID, Hist1, [],
            "No encontré ese trámite. ¿Me lo describís de otra forma?", Respuesta)
    ).

preguntar_por_candidatos(UserID, Candidatos, Hist1, Respuesta) :-
    (   Candidatos = [Primero|_],
        get_dict(tipo, Primero, pendiente)
    ->  mensaje_pendientes(Candidatos, Respuesta)
    ;   mensaje_candidatos(Candidatos, Respuesta)
    ),
    responder_busqueda(UserID, Hist1, Candidatos, Respuesta).

confirmar_tramite_candidato(UserID, Candidato, Hist1, Respuesta) :-
    Codigo = Candidato.codigo,
    (   catch(tramite_codigo_nombre_descripcion_motor(Codigo, Nombre, _, _), _, fail)
    ->  format(string(Respuesta), "Encontré este trámite: «~w». ¿Querés iniciarlo?", [Nombre]),
        historial_agregar(Hist1, assistant-Respuesta, HistFinal),
        assert_estado(UserID, confirmar_tramite, _{tramite:Codigo, historia:HistFinal}, [])
    ;   responder_busqueda(UserID, Hist1, [],
            "No encontré ese trámite en el catálogo. ¿Me decís el nombre completo?", Respuesta)
    ).

ejecutar_seleccion_candidato(UserID, Candidato, Hist1, Respuesta) :-
    (   get_dict(tipo, Candidato, pendiente)
    ->  retomar_pendiente_candidato(UserID, Candidato, Hist1, Respuesta)
    ;   confirmar_tramite_candidato(UserID, Candidato, Hist1, Respuesta)
    ).

retomar_pendiente_candidato(UserID, Candidato, Hist1, Respuesta) :-
    TramiteID = Candidato.tramite_id,
    (   catch(tramite_pendiente(UserID, TramiteID, Contexto, Pasos), _, fail)
    ->  retract_tramite_pendiente(UserID, TramiteID, Contexto, Pasos),
        catch(tramite_codigo_nombre_descripcion_motor(Contexto.tramite, Nombre, _, _), _, fail),
        format(string(Respuesta), "Trámite pendiente: «~w». ¿Querés retomarlo?", [Nombre]),
        historial_agregar(Hist1, assistant-Respuesta, HistFinal),
        put_dict(historia, Contexto, HistFinal, ContextoNuevo),
        assert_estado(UserID, confirmar_continuar_tramite, ContextoNuevo, Pasos)
    ;   responder_busqueda(UserID, Hist1, [],
            "No encontré ese trámite pendiente. ¿Qué trámite querés realizar?", Respuesta)
    ).

retomar_pendientes(UserID, Hist1, Respuesta) :-
    pendientes_candidatos(UserID, Pendientes),
    (   Pendientes == []
    ->  responder_busqueda(UserID, Hist1, [],
            "No tenés trámites pendientes. ¿Qué trámite querés realizar?", Respuesta)
    ;   Pendientes = [Candidato]
    ->  retomar_pendiente_candidato(UserID, Candidato, Hist1, Respuesta)
    ;   mensaje_pendientes(Pendientes, Respuesta),
        responder_busqueda(UserID, Hist1, Pendientes, Respuesta)
    ).

responder_busqueda(UserID, Hist1, Candidatos, Respuesta) :-
    historial_agregar(Hist1, assistant-Respuesta, HistFinal),
    put_dict(candidatos, _{historia:HistFinal}, Candidatos, Contexto),
    assert_estado(UserID, buscar_tramite, Contexto, []).

% Variante con mensaje explicito; equivale a unificar Respuesta y delegar.
responder_busqueda(UserID, Hist1, Candidatos, Mensaje, Respuesta) :-
    Respuesta = Mensaje,
    responder_busqueda(UserID, Hist1, Candidatos, Respuesta).

pendientes_candidatos(UserID, Candidatos) :-
    findall(_{tipo:pendiente, tramite_id:TramiteID, codigo:Codigo,
              nombre:Nombre, entidad:Entidad},
            (   tramite_pendiente(UserID, TramiteID, Contexto, _),
                catch(get_dict(tramite, Contexto, Codigo), _, fail),
                catch(tramite_codigo_nombre_descripcion_motor(Codigo, Nombre0, _, Info), _, fail),
                a_texto(Nombre0, Nombre),
                (   is_dict(Info), get_dict(entidad, Info, Entidad0), Entidad0 \== ""
                ->  Entidad = Entidad0
                ;   Entidad = ""
                )
            ),
            Candidatos0),
    sort(Candidatos0, Candidatos).

mensaje_candidatos(Candidatos, Respuesta) :-
    (   Candidatos = [Unico]
    ->  nombre_candidato(Unico, Nombre),
        format(string(Respuesta),
               "Encontré este trámite: «~s». ¿Querés iniciarlo? Respondé sí o no.", [Nombre])
    ;   findall(Linea, linea_candidato(Candidatos, Linea), Lineas),
        atomic_list_concat(Lineas, "\n", Lista),
        format(string(Respuesta),
               "Encontré varias opciones:\n~s\n\n¿Cuál querés? Respondé con el número o el nombre.",
               [Lista])
    ).

mensaje_pendientes(Pendientes, Respuesta) :-
    findall(Linea, linea_candidato(Pendientes, Linea), Lineas),
    atomic_list_concat(Lineas, "\n", Lista),
    format(string(Respuesta),
           "Tenés estos trámites pendientes:\n~s\n\n¿Cuál querés retomar? Respondé con el número o el nombre.",
           [Lista]).

linea_candidato(Candidatos, Linea) :-
    nth1(Indice, Candidatos, Candidato),
    nombre_candidato(Candidato, Nombre0),
    capitalizar(Nombre0, Nombre),
    entidad_candidato(Candidato, Entidad),
    (   Entidad \== ""
    ->  format(string(Linea), "~w) ~s — ~s", [Indice, Nombre, Entidad])
    ;   format(string(Linea), "~w) ~s", [Indice, Nombre])
    ).

nombre_candidato(Candidato, Nombre) :-
    (   get_dict(nombre, Candidato, Nombre0)
    ->  a_texto(Nombre0, Nombre)
    ;   Nombre = "trámite"
    ).

entidad_candidato(Candidato, Entidad) :-
    (   get_dict(entidad, Candidato, Entidad0),
        Entidad0 \== ""
    ->  a_texto(Entidad0, Entidad)
    ;   Entidad = ""
    ).


% ——————————————————————————————————————
% FASE 2: CONFIRMAR TRAMITE
% ——————————————————————————————————————

procesar_fase(UserID, confirmar_tramite, Line, Respuesta) :-
    retract_estado(UserID, confirmar_tramite, Contexto, _),
    historia_de_contexto(Contexto, Historia0),
    historial_agregar(Historia0, user-Line, Hist1),
    resolver_confirmacion(Line, Hist1, D),
    decision_intent(D, Intent),
    (   Intent == "confirmar_si"
    ->
          T = Contexto.tramite,
          tramite_codigo_nombre_descripcion_motor(T, Nombre, Descripcion, DictMotor),
          %	informacion_tramite(T, Contexto.tramite, Asincronico,Auth, Descripcion,Aut),
          % aca consultar automatizado
          (   DictMotor.'Automatizado' == true ->
                  % automatizado: mostrar la descripción y preguntar si se ejecuta
                  format(string(Respuesta),
                         "Perfecto, ésta es la información para el trámite «~w»: ~n ~w ~n Instrucciones: ~w ~n ¿Querés que lo ejecute ahora?", [Nombre, Descripcion, DictMotor.'Descripcion']),
                  historial_agregar(Hist1, assistant-Respuesta, HistFinal),
                  assert_estado(UserID, elegir_modo_tramite, _{tramite:T, historia:HistFinal}, [])
          ;
              % no es automatizado, dar informacion y seguir con el dialog %%%% Dar Información del Tramite %%%%
              format(string(Respuesta),
                     "Perfecto, ésta es la información para el trámite «~w»: ~n ~w ~n Instrucciones: ~w ~n  En que mas te puedo ayudar?", [Nombre, Descripcion, DictMotor.'Descripcion'])
          )
    ;   Intent == "confirmar_no"
    ->  Respuesta = "De acuerdo, contame entonces qué trámite querés hacer.",
        volver_a_buscar(UserID, Hist1, Respuesta)
    ;   Intent == "pausar_tramite"
    ->  Respuesta = "De acuerdo. Cuando quieras lo retomamos. ¿Qué trámite querés realizar?",
        volver_a_buscar(UserID, Hist1, Respuesta)
    ;   Intent == "cancelar_tramite"
    ->  Respuesta = "De acuerdo, no iniciamos el trámite. ¿Qué trámite querés realizar?",
        volver_a_buscar(UserID, Hist1, Respuesta)
    ;   Intent == "despedida"
    ->  finalizar_conversacion(UserID, Respuesta)
    ;   Respuesta = "Perdón, ¿podés responder sí o no?",
        assert_estado(UserID, confirmar_tramite, Contexto, [])
    ).

% ——————————————————————————————————————
% FASE 2.5 : ELEGIR MODO TRAMITE (confirmar ejecución tras descripción)
% ——————————————————————————————————————

procesar_fase(UserID, elegir_modo_tramite, Line, Respuesta) :-
    retract_estado(UserID, elegir_modo_tramite, Contexto, _),
    historia_de_contexto(Contexto, Historia0),
    historial_agregar(Historia0, user-Line, Hist1),
    resolver_confirmacion(Line, Hist1, D),
    decision_intent(D, Intent),
    (   Intent == "confirmar_si"
    -> iniciar_ejecucion_tramite(UserID, Contexto, Respuesta)
    ;   Intent == "confirmar_no"
    ->  Respuesta = "De acuerdo, no lo ejecutamos. ¿Qué trámite querés realizar?",
        volver_a_buscar(UserID, Hist1, Respuesta)
    ;   Intent == "pausar_tramite"
    ->  Respuesta = "De acuerdo. Cuando quieras lo retomamos. ¿Qué trámite querés realizar?",
        volver_a_buscar(UserID, Hist1, Respuesta)
    ;   Intent == "cancelar_tramite"
    ->  Respuesta = "De acuerdo, cancelamos el trámite. ¿Qué trámite querés realizar?",
        volver_a_buscar(UserID, Hist1, Respuesta)
    ;   Intent == "despedida"
    ->  finalizar_conversacion(UserID, Respuesta)
    ; Respuesta = "Perdón, ¿querés que lo ejecute o no?",
      assert_estado(UserID, elegir_modo_tramite, Contexto, [])
    ).

% ——————————————————————————————————————
% FASE 2.6 : CONFIRMAR CONTINUAR TRAMITE
% ——————————————————————————————————————

procesar_fase(UserID, confirmar_continuar_tramite, Line, Respuesta) :-
    retract_estado(UserID, confirmar_continuar_tramite, Contexto, P),
    historia_de_contexto(Contexto, Historia0),
    historial_agregar(Historia0, user-Line, Hist1),
    resolver_confirmacion(Line, Hist1, D),
    decision_intent(D, Intent),
    (   Intent == "confirmar_si"
    ->
          T = Contexto.tramite,
          tramite_codigo_nombre_descripcion_motor(T, Nombre, _, _),
          %	informacion_tramite(T, Contexto.tramite, Asincronico,_Auth,_,_),
          ejecutar_tramite(UserID, Contexto, P,
                           "Perfecto, continuamos con el trámite «~w». ~s",
                           Nombre, Respuesta)
    ;   Intent == "confirmar_no"
    ->  guardar_pendiente(UserID, Contexto, P),
        Respuesta = "De acuerdo, contame entonces qué trámite querés hacer.",
        volver_a_buscar(UserID, Hist1, Respuesta)
    ;   Intent == "pausar_tramite"
    ->  guardar_pendiente(UserID, Contexto, P),
        Respuesta = "Perfecto 👍 Dejamos el trámite en pausa. Cuando quieras lo retomamos.",
        volver_a_buscar(UserID, Hist1, Respuesta)
    ;   Intent == "cancelar_tramite"
    ->  Respuesta = "De acuerdo, cancelamos el trámite. ¿Qué trámite querés realizar?",
        volver_a_buscar(UserID, Hist1, Respuesta)
    ;   Intent == "despedida"
    ->  guardar_pendiente(UserID, Contexto, P),
        finalizar_conversacion(UserID, Respuesta)
    ;   Respuesta = "Perdón, ¿podés responder sí o no?",
        assert_estado(UserID, confirmar_continuar_tramite, Contexto, P)
    ).

% ——————————————————————————————————————
% FASE 3 : EJECUTAR TRAMITE
% ——————————————————————————————————————


procesar_fase(UserID, ejecutar_tramite, Line, Respuesta) :-
    retract_estado(UserID, ejecutar_tramite, Contexto, Pasos),
    historia_de_contexto(Contexto, Historia0),
    historial_agregar(Historia0, user-Line, Hist1),
    (   Pasos = [Paso|Restantes]
    ->  ejecutar_paso_tramite(UserID, Contexto, Paso, Restantes, Line, Hist1, Respuesta)
    ;   Respuesta = "El trámite ya está en proceso. ¿En qué más te puedo ayudar?"
    ).


ejecutar_paso_tramite(UserID, Contexto, Paso, Restantes, Line, Hist1, Respuesta) :-
    Paso = paso(Id, _, _, Tipo, Opciones),
    T = Contexto.tramite,
    tramite_codigo_nombre_descripcion_motor(T, _, _, DictMotor),
    (   catch(extraer_dato(Tipo, Opciones, Line, ok(Line1)), Error,
              (   format(user_output, "❌ Error extrayendo dato para ~w: ~w~n", [UserID, Error]),
                  fail
              ))
    ->  assert_dato_tramite(UserID, DictMotor.codigochita, Contexto.tramiteid, Id, Line1),
        ejecutar_tramite(UserID, Contexto, Restantes, "~w~s", '', Respuesta)
    ;   resolver_control_paso(Line, Hist1, Decision),
        aplicar_control_paso(Decision, UserID, Contexto, Paso, Restantes, Respuesta)
    ).

%!  resolver_control_paso(+Line, +Historia, -Decision) is det.
%
%   Actos de control durante la recoleccion de datos.  Las reglas cubren las
%   frases completas; en hybrid/llm el LLM solo se consulta si no hubo acto.
resolver_control_paso(Line, Hist1, Decision) :-
    acto_dialogo(Line, Acto),
    (   Acto == despedida
    ->  Decision = despedida,
        registrar_decision(ejecutar_tramite, dcg, despedida)
    ;   Acto == pausa
    ->  Decision = pausa,
        registrar_decision(ejecutar_tramite, dcg, pausa)
    ;   Acto == cancelacion
    ->  Decision = cancelacion,
        registrar_decision(ejecutar_tramite, dcg, cancelacion)
    ;   Acto == reanudacion
    ->  Decision = continuar,
        registrar_decision(ejecutar_tramite, dcg, continuar)
    ;   Acto \== ninguno
    ->  Decision = ambiguo,
        registrar_decision(ejecutar_tramite, dcg, ambiguo)
    ;   modo_nlu(rules)
    ->  Decision = ambiguo,
        registrar_decision(ejecutar_tramite, fallback, ambiguo)
    ;   catch(con_tiempo(resolver_intencion_cont(Hist1, R), Ms),
              Error,
              (   R = error(Error),
                  Ms = 0
              )),
        (   R = ok(D0)
        ->  decision_intent(D0, Intent),
            (   memberchk(Intent, ["despedida","pausar_tramite","cancelar_tramite"])
            ->  decision_control(Intent, Decision),
                registrar_decision(ejecutar_tramite, llm, Intent,
                                   _{latencia_ms:Ms})
            ;   Decision = ambiguo,
                registrar_decision(ejecutar_tramite, llm, ambiguo,
                                   _{latencia_ms:Ms})
            )
        ;   R = error(Motivo),
            reportar_llm_fallido(control, Motivo),
            Decision = ambiguo,
            registrar_decision(ejecutar_tramite, fallback, ambiguo,
                               _{latencia_ms:Ms})
        )
    ).

% El control interno usa los mismos atomos que los actos deterministas.
decision_control("despedida", despedida) :-
    !.
decision_control("pausar_tramite", pausa) :-
    !.
decision_control("cancelar_tramite", cancelacion).

aplicar_control_paso(pausa, UserID, Contexto, Paso, Restantes, Respuesta) :-
    !,
    guardar_pendiente(UserID, Contexto, [Paso|Restantes]),
    Respuesta = "Perfecto 👍 Dejamos el trámite en pausa. Cuando quieras lo retomamos.".
aplicar_control_paso(despedida, UserID, Contexto, Paso, Restantes, Respuesta) :-
    !,
    guardar_pendiente(UserID, Contexto, [Paso|Restantes]),
    finalizar_conversacion(UserID, Respuesta).
aplicar_control_paso(cancelacion, _, _, _, _, Respuesta) :-
    !,
    Respuesta = "De acuerdo, cancelamos el trámite. ¿Qué trámite querés realizar?".
aplicar_control_paso(continuar, UserID, Contexto, Paso, Restantes, Respuesta) :-
    !,
    repregunta_deterministica(Paso, Respuesta),
    assert_estado(UserID, ejecutar_tramite, Contexto, [Paso|Restantes]).
aplicar_control_paso(_, UserID, Contexto, Paso, Restantes, Respuesta) :-
    repregunta_deterministica(Paso, Respuesta),
    assert_estado(UserID, ejecutar_tramite, Contexto, [Paso|Restantes]).


procesar_busqueda(UserID, Hist1, D, Accion, Respuesta) :-
    respuesta_decision_segura(D, "¿Qué trámite querés realizar?", RespuestaBase),
    (   Accion == "despedida"
    ->  finalizar_conversacion(UserID, Respuesta)
    ;   Accion == "retomar_pendiente"
    ->  decision_valor(D, tramite_id, null, TramiteIDVal),
        (   TramiteIDVal \== null,
            TramiteIDVal \== "",
            normalizar_tramite_id(TramiteIDVal, TramiteIDA),
            catch(tramite_pendiente(UserID, TramiteIDA, CtxPend, Pasos), _, fail),
            catch(tramite_codigo_nombre_descripcion_motor(CtxPend.tramite, TramitePendiente, _, _), _, fail)
        ->  retract_tramite_pendiente(UserID, TramiteIDA, CtxPend, Pasos),
            put_dict(historia, CtxPend, Hist1, CtxPendNuevo),
            assert_estado(UserID, confirmar_continuar_tramite, CtxPendNuevo, Pasos),
            format(string(Respuesta), "Trámite pendiente: «~w». ¿Querés retomarlo?", [TramitePendiente])
        ;   assert_estado(UserID, buscar_tramite, _{historia:Hist1}, []),
            Respuesta = "No encontré ese trámite pendiente. ¿Qué trámite querés realizar?"
        )
    ;   Accion == "iniciar_nuevo"
    ->  decision_valor(D, tramite_nuevo, null, TramiteNuevoVal),
        (   TramiteNuevoVal \== null,
            TramiteNuevoVal \== "",
            normalizar_codigo_tramite(TramiteNuevoVal, TramiteCod),
            catch(tramite_codigo_nombre_descripcion_motor(TramiteCod, TramiteA, _, _), _, fail)
        ->  format(string(Respuesta), "Encontré este trámite: «~w». ¿Querés iniciarlo?", [TramiteA]),
            historial_agregar(Hist1, assistant-Respuesta, HistFinal),
            assert_estado(UserID, confirmar_tramite, _{tramite:TramiteCod, historia:HistFinal}, [])
        ;   assert_estado(UserID, buscar_tramite, _{historia:Hist1}, []),
            Respuesta = "No pude identificar ese trámite. ¿Me decís el nombre completo?"
        )
    ;   Accion == "error"
    ->  Respuesta = RespuestaBase,
        assert_estado(UserID, buscar_tramite, _{historia:[assistant-Respuesta]}, [])
    ;   Respuesta = RespuestaBase,
        historial_agregar(Hist1, assistant-Respuesta, HistFinal),
        assert_estado(UserID, buscar_tramite, _{historia:HistFinal}, [])
    ).


% ———————————————————————————————————————————————————————
% Predicados auxiliares de procesamiento de fases
% ———————————————————————————————————————————————————————

%identificado(_,_) :- !. % deshabilidado por ahora
identificado(0, _) :- !. % no requiere identificación
identificado(D, UserID) :-
    D \= 0,
    usuario_identificado(UserID, _, Fecha_Expiracion),
    get_time(TimestampActual),
    parse_time(Fecha_Expiracion, TimestampExpiracion),
    (
        TimestampActual < TimestampExpiracion  % la identificación es válida si no ha expirado
    ->  true
    ;   % identificación expiró, eliminar registro
        retract_usuario_identificado(UserID, _, _),
        fail
    ).

json_get_case(Dict, Key, Val) :-
    get_dict(Key, Dict, Val), !.
json_get_case(Dict, Key, Val) :-
    atom_codes(Key, [C0|Rest]),
    (   C0 >= 65, C0 =< 90 -> C1 is C0 + 32
    ;   C0 >= 97, C0 =< 122 -> C1 is C0 - 32
    ),
    atom_codes(Key2, [C1|Rest]),
    get_dict(Key2, Dict, Val), !.

verificacion_de(Dict, Verif) :-
    json_get_case(Dict, verificacion, Verif),
    \+ json_get_case(Dict, respuestaOK, false).

mensaje_error(Dict, ME) :-
    json_get_case(Dict, msgErr, ME), !.
mensaje_error(_, "").

solicitar_identificacion(UserID, Dict) :-
    uuid(Uuid),
    format(string(UuidStr), "~w", [Uuid]),
    split_string(UuidStr, "-", "", Partes),
    atomics_to_string(Partes, Hex),
    sub_string(Hex, 0, 12, _, Cola),
    string_concat("ch", Cola, CredentialID),
    getenv('FLASKURL', FlaskURL),
    atom_concat(FlaskURL, '/identificacion_usuario', WebhookURL),
    www_form_encode(WebhookURL, WebhookURLEnc),
    ( getenv('SOVRA_PEDIR_VERIFICACION_URL', SovraURL)
    -> true
    ;   SovraURL = 'https://thinknetc3.ddns.net/chitaV2/APISovraV2/api/Sovra/PedirVerificacion'
    ),
    format(string(URL),
           "~w?URLRespuesta=~w&ModoQR=1&Dimension=655",
           [SovraURL, WebhookURLEnc]),
    DCQL =
        _{dcql_query:
          _{credentials:
            [_{id: CredentialID,
               format: "vc+sd-jwt",
               claims:
               [_{path:["Apellido"]},
                _{path:["Nombres"]},
                _{path:["CUIT"]},
                _{path:["FechaNacimiento"]},
                _{path:["Entidad"]}]
            }]
        }},
    ( getenv('SOVRA_TOKEN', T) -> true ; T = 'kjedWBHKJHWEBJXNDLWKED87OWLAKJSBDA' ),
    atom_concat('Bearer ', T, Bearer),
    catch(
        http_post(
            URL,
            json(DCQL),
            Resp,
            [ request_header('Authorization'=Bearer),
              timeout(30),
              json_object(dict)
            ]
        ),
        E, %%%%%%% log %%%%%%%%
        format(user_output, "❌ Error solicitando identificación para usuario ~w: ~w~n", [UserID, E])% ,
        % Resp = _{msgErr:"sin respuesta del servicio de identidad"}
        %  %%%%%%% log %%%%%%%%
    ),
    (   is_dict(Resp)
    ->  Dict = Resp
    ;   catch(atom_json_dict(Resp, Dict, []),
              E2,
              (   format(user_output, "❌ Respuesta no-JSON de PedirVerificacion para usuario ~w: ~w~n", [UserID, E2]),
                  Dict = _{msgErr:"respuesta inválida del servicio de identidad"}
              ))
    ),
    (   verificacion_de(Dict, Verif),
        get_dict(session_id, Verif, _)
    ->  assert_identificacion_pendiente(CredentialID, UserID)
    ;   mensaje_error(Dict, ME),
        format(user_output, "❌ PedirVerificacion rechazada para usuario ~w: ~s~n", [UserID, ME])
    ).


iniciar_ejecucion_tramite(UserID, Contexto, Respuesta) :-
    T = Contexto.tramite,
    tramite_codigo_nombre_descripcion_motor(T, Nombre, _, DictMotor),
    uuid(TramiteID),
    (   getenv('KAFKA_TOPICO_ENVIO', TopicEnvio) -> true
    ;   TopicEnvio = "tramitesPrueba"
    ),
    (   getenv('KAFKA_TOPICO_RESPUESTA', TopicRespuesta) -> true
    ;   TopicRespuesta = "tramitesAsincronicos"
    ),
    (   getenv('KAFKA_BROKER', KafkaBroker) -> true
    ;   KafkaBroker = "66.70.179.213:9092"
    ),
    ContextoNuevo = Contexto.put(topic, TopicEnvio)
                    .put(tramiteid, TramiteID)
                    .put(url, KafkaBroker)
                    .put(topicomotor, TopicRespuesta)
                    .put(urlmotor, KafkaBroker)
                    .put(instanciatramite, -1)
                    .put(instanciastep, -1)
                    .put(codigostep, -1)
                    .put(accion, 3),
    flujo_tramite_codigo_pasos(DictMotor.codigochita, P),
    %		  flujo_tramite(T, P ),
    (
        identificado(DictMotor.loginNecesario, UserID)
    ->
            ejecutar_tramite(UserID,
                             ContextoNuevo, P, "Perfecto, iniciemos el trámite «~w». ~s", Nombre, Respuesta)
    ;
        %% log %%%%%%% log %%%%%%%%
        format(user_output, "usuario no identificado, se solicita identificacion para continuar ~w~n", [UserID]),
        %% log %%%%%%% log %%%%%%%%
        solicitar_identificacion(UserID, Resp),
        %% log %%%%%%% log %%%%%%%%
        format(user_output, "respuesta de solicitud de identificacion dict ~w~n", [Resp]),
        %% log %%%%%%% log %%%%%%%%
        (   verificacion_de(Resp, Verif),
            json_get_case(Verif, authorization_request_uri_ref, OpenIdURI),
            OpenIdURI \== ""
        ->  www_form_encode(OpenIdURI, OpenIdURICod),
            getenv('FLASKURL', FlaskURL),
            atomic_list_concat(['Por favor identifícate para continuar: ', FlaskURL, '/identificar?vp=', OpenIdURICod], Respuesta),
            ContextoEspera = ContextoNuevo.put(auth_required, true).put(deep_link_verificacion, OpenIdURI)
        ;   mensaje_error(Resp, ME0),
            ( sub_string(ME0, 0, 120, _, ME) -> true ; ME = ME0 ),
            format(string(Respuesta),
                   "No pude iniciar la verificación de identidad: ~s. Intentá de nuevo en unos minutos.",
                   [ME]),
            ContextoEspera = ContextoNuevo.put(auth_required, true)
        ),
        assert_tramite_en_espera(UserID, T, TramiteID, ContextoEspera)
    ).


ejecutar_tramite(UserID, Contexto, Pasos, Caption, Tram, Respuesta) :-
    ( Pasos = [Prox|_]
    ->  generar_pregunta_chatgpt(Contexto, Prox, Pregunta),
        format(string(Respuesta), Caption, [Tram, Pregunta]),
        assert_estado(UserID, ejecutar_tramite, Contexto, Pasos)
    ;
      tramite_completado(UserID, Contexto, Respuesta)
    ).

tramite_completado(UserID, Contexto, Respuesta) :-
    guardar_preguntas_cache,
    Tramite = Contexto.tramite,
    tramite_codigo_nombre_descripcion_motor(Tramite, _, _, DictMotor),
    T = DictMotor.codigochita,
    Asincronico = DictMotor.asincronico,
    TramiteID = Contexto.tramiteid,
    (   usuario_identificado(UserID, Token, _) -> true ; Token = ""   ),
    (   catch(exportar_tramite(UserID, T, TramiteID, Token, Contexto), Error,
              (   reportar_error(exportacion(TramiteID), Error),
                  fail
              ))
    ->  (   Asincronico == true
        ->  Respuesta = "Tu trámite se está procesando,  te avisaremos cuando esté listo.\n\n¿En qué otro trámite te puedo ayudar?"
        ;   Respuesta = "Tramite en proceso\n"
        ),
        recordar_en_espera(UserID, Tramite, TramiteID, Contexto)
    ;   ContextoError = Contexto.put(export_fallido, true),
        recordar_en_espera(UserID, Tramite, TramiteID, ContextoError),
        Respuesta = "No pudimos enviar el trámite al motor. Tus datos quedaron guardados; intentá de nuevo en unos minutos."
    ).

%!  recordar_en_espera(+UserID, +Tramite, +TramiteID, +Contexto) is det.
%
%   Deja un unico tramite en espera por TramiteID; el reintento de un mismo
%   callback no acumula hechos duplicados.
recordar_en_espera(UserID, Tramite, TramiteID, Contexto) :-
    catch(retractall_tramite_en_espera(UserID, _, TramiteID, _), _, true),
    assert_tramite_en_espera(UserID, Tramite, TramiteID, Contexto).

%!  exportar_tramite(+UserID, +Tramite, +TramiteID, +Token, +Contexto) is det.
%
%   Punto de salida hacia Kafka.  Los tests instalan exportar_tramite_hook/5
%   para capturar el payload sin llamar al bridge.
exportar_tramite(UserID, Tramite, TramiteID, Token, Contexto) :-
    (   exportar_tramite_hook(UserID, Tramite, TramiteID, Token, Contexto)
    ->  true
    ;   exportar_datos_tramite_kafka(UserID, Tramite, TramiteID, Token, Contexto)
    ).


% (   Asincronico == true
% ->
% 	exportar_datos_tramite_kafka(UserID,T,TramiteID,Contexto.topic,"tramitesAsincronicos",Token),
% 	MensajeKafka = "Tu trámite se está procesando,  te avisaremos cuando esté listo.",
% 	assert_tramite_en_espera(UserID,Tramite,TramiteID,Contexto)
% ;
% 	exportar_datos_tramite_kafka(UserID,T,TramiteID,Contexto.topic,"tramitesResultados",Token),
% 	esperar_respuesta_kafka(UserID,T,TramiteID,MensajeKafka)
% ),
% format(string(Respuesta),
% 	   "~s\n\n¿En qué otro trámite te puedo ayudar?",
% 	   [MensajeKafka]).



% ——————————————————————————————————————
% Detección de Intencione por LLM
% ——————————————————————————————————————


% ——————————————————————————————————————
% Detección flexible de trámite por LLM
% ——————————————————————————————————————

normalizar_tramite_id(Dato, Codigo) :-
    atom(Dato),
    !,
    Codigo = Dato.

normalizar_tramite_id(Dato, Codigo) :-
    number(Dato),
    catch(atom_number(Codigo, Dato), _, fail).

normalizar_tramite_id(Dato, Codigo) :-
    string(Dato),
    catch(atom_string(Codigo, Dato), _, fail).

normalizar_codigo_tramite(Dato, Codigo) :-
    number(Dato),
    !,
    Codigo = Dato.

normalizar_codigo_tramite(Dato, Codigo) :-
    string(Dato),
    catch(number_string(Codigo, Dato), _, fail).

normalizar_codigo_tramite(Dato, Codigo) :-
    atom(Dato),
    catch(atom_number(Dato, Codigo), _, fail).


pendientes_usuario(UserID, Pendientes) :-
    findall(
        _{tramite_id:ID, tramite:T, entidad:E, categoria:Cat},
        (
            tramite_pendiente(UserID, ID, Contexto, _),
            tramite_codigo_nombre_descripcion_motor(Contexto.tramite, T, _, DictMotor),
            E = DictMotor.get(entidad, ""),
            tramite_json:categoria_de_nombre(T, Cat)
        ),
        L
    ),
    atom_json_dict(Pendientes, _{pendientes:L}, [as(string)]).

% El usuario escribió: «~s».

resolver_intencion_llm(Historia, Pendientes, Tramites, Decision) :-
    format(string(Prompt),
           "Eres un asistente para trámites administrativos argentinos.\nTu tarea es identificar qué trámite quiere realizar el usuario.\n\n=== ESTRATEGIA DE ACOTAMIENTO ===\nSeguí estos pasos en orden:\n\nPASO 1 — Determinar continuar pendiente vs iniciar nuevo:\n  Si hay trámites PENDIENTES y el usuario no aclara su intención,\n  preguntale primero si quiere CONTINUAR uno pendiente o INICIAR algo nuevo.\n\nPASO 2 — Acotar por MUNICIPIO/ENTIDAD:\n  Si hay varios candidatos, revisá el campo \"entidad\" de cada trámite.\n  Preguntale al usuario de qué municipio/entidad es el trámite\n  (ej: \"¿El trámite es para el municipio de Escobar?\",\n   \"¿Es para la Municipalidad o para Perico?\").\n\nPASO 3 — Acotar por CATEGORÍA:\n  Si sigue habiendo varios, preguntá por la categoría del trámite\n  (ej: \"¿Buscás un certificado, una licencia, un permiso o una inscripción?\",\n   \"¿Es un duplicado o una renovación?\").\n\nPASO 4 — Confirmar por NOMBRE:\n  Si quedan pocas opciones, preguntá directamente por el nombre.\n\n=== LISTA DE TRÁMITES PENDIENTES (continuar): ===\n~s\n\n=== LISTA DE TRÁMITES DISPONIBLES (iniciar nuevo): ===\n~s\n\n=== REGLAS ===\n- \"retomar_pendiente\": SOLO para trámites de la lista PENDIENTES. Indicá su \"tramite_id\" (uuid de la sesión pendiente).\n- \"iniciar_nuevo\": SOLO para trámites de la lista DISPONIBLES. Indicá su \"codigo\" como \"tramite_nuevo\".\n- \"despedida\": SOLO si el usuario se está despidiendo (chau, hasta luego, nos vemos, me voy, gracias por todo). Indicá \"respuesta\" con una despedida breve.\n- \"preguntar\": cuando no puedas determinar con certeza. IMPORTANTE: la respuesta debe ser una pregunta ESPECÍFICA de acotamiento según los pasos 1-4 (no una pregunta genérica).\n- Si la lista PENDIENTES está vacía, pasá directamente al paso 2 sin mencionarla.\n- Si la lista DISPONIBLES está vacía, pedí al usuario que describa el trámite con otras palabras.\n- IMPORTANTE: los \"codigo\" y \"tramite_id\" son datos internos que el usuario NO conoce. Nunca los menciones en \"respuesta\": referite a los trámites únicamente por su nombre.\n\nRespondé ÚNICAMENTE en JSON (sin texto adicional):\n\n{\n  \"accion\": \"retomar_pendiente\" | \"iniciar_nuevo\" | \"preguntar\" | \"despedida\",\n  \"tramite_id\": \"uuid\" | null,\n  \"tramite_nuevo\": \"codigo\" | null,\n  \"respuesta\": \"texto breve de la pregunta de acotamiento o confirmación\"\n}\n\n",
           [Pendientes, Tramites]),
    historial_para_llm(Historia, 8, Reciente),
    H2 = [system-Prompt|Reciente],
    con_tiempo(llm_json(H2, busqueda, Resultado), Ms),
    (   Resultado = ok(D0)
    ->  decision_accion(D0, Accion),
        registrar_decision(buscar_tramite, llm, Accion, _{latencia_ms:Ms}),
        normalizar_decision_busqueda(D0, Decision)
    ;   Resultado = error(Motivo),
        registrar_decision(buscar_tramite, fallback, sin_llm, _{latencia_ms:Ms}),
        (   llm_error_de_formato(Motivo)
        ->  Decision = _{accion:"preguntar", tramite_id:null, tramite_nuevo:null,
                         respuesta:"No pude interpretar tu pedido. ¿Me contás qué trámite querés realizar?"}
        ;   reportar_llm_fallido(busqueda, Motivo),
            Decision = _{accion:"error", tramite_id:null, tramite_nuevo:null,
                         respuesta:"Lo siento, no pude entender tu respuesta. ¿Podrías aclarar qué trámite te interesa?"}
        )
    ).

%!  historial_max(-N) is det.
%
%   CHITA_HIST_MAX acota el historial persistido (default 20 mensajes).  Un
%   valor invalido o menor que 2 cae al default.
historial_max(N) :-
    (   getenv('CHITA_HIST_MAX', Valor),
        Valor \== '',
        catch(a_entero(Valor, N0), _, fail),
        N0 >= 2
    ->  N = N0
    ;   N = 20
    ).

%!  historial_agregar(+Historia, +Mensaje, -HistoriaNueva) is det.
%
%   Agrega al final y descarta los mensajes mas viejos.  Se aplica en cada
%   escritura para que el estado persistido no crezca sin limite.
historial_agregar(Historia0, Mensaje, Historia) :-
    (   is_list(Historia0) -> true ; Historia0 = [] ),
    append(Historia0, [Mensaje], Larga),
    historial_max(N),
    length(Larga, Largo),
    (   Largo > N
    ->  Descartar is Largo - N,
        length(Prefijo, Descartar),
        append(Prefijo, Historia, Larga)
    ;   Historia = Larga
    ).

%!  historia_de_contexto(+Contexto, -Historia) is det.
historia_de_contexto(Contexto, Historia) :-
    (   catch(get_dict(historia, Contexto, H0), _, fail),
        is_list(H0)
    ->  Historia = H0
    ;   Historia = []
    ).

%!  historial_para_llm(+Historia, +N, -Reciente) is det.
%
%   Segunda defensa: aunque el historial persistido ya viene acotado por
%   historial_agregar/3, recorta a los ultimos N mensajes antes del prompt.
historial_para_llm(Historia, N, Reciente) :-
    length(Historia, Largo),
    (   Largo =< N
    ->  Reciente = Historia
    ;   Skip is Largo - N,
        length(Prefijo, Skip),
        append(Prefijo, Reciente, Historia)
    ).


%!  normalizarjson(+Texto, -Json) is det.
%
%   Extrae el primer objeto JSON de la respuesta del LLM, aunque venga
%   envuelto en un fence, con texto antes/después o con saltos de línea
%   distintos.
normalizarjson(Texto0, Resp) :-
    (   string(Texto0) -> S0 = Texto0
    ;   atom(Texto0) -> atom_string(Texto0, S0)
    ;   format(string(S0), "~w", [Texto0])
    ),
    string_codes(S0, Codes0),
    (   append(_, [123|Despues], Codes0),
        reverse(Despues, Rev),
        append(_, [125|AntesRev], Rev),
        reverse(AntesRev, Medio),
        append(Medio, [125], Cuerpo),
        RespCodes = [123|Cuerpo]
    ->  string_codes(Resp, RespCodes)
    ;   Resp = S0
    ).

normalizar_decision_busqueda(D0, D) :-
    decision_texto(D0, accion, "preguntar", Accion0),
    (   memberchk(Accion0, ["retomar_pendiente","iniciar_nuevo","preguntar","despedida","error"])
    ->  Accion = Accion0
    ;   Accion = "preguntar"
    ),
    decision_valor(D0, tramite_id, null, TramiteID),
    decision_valor(D0, tramite_nuevo, null, TramiteNuevo),
    respuesta_decision_segura(D0, "¿Qué trámite querés realizar?", Respuesta),
    D = _{accion:Accion, tramite_id:TramiteID,
          tramite_nuevo:TramiteNuevo, respuesta:Respuesta}.

% La respuesta del LLM se muestra solo si pasa el filtro; si no, se usa la
% plantilla determinista.
respuesta_decision_segura(D, Default, Respuesta) :-
    respuesta_decision(D, Default, Respuesta0),
    (   sanitizar_respuesta_llm(Respuesta0, Respuesta1)
    ->  Respuesta = Respuesta1
    ;   Respuesta = Default
    ).

%!  sanitizar_respuesta_llm(+Texto, -Respuesta) is semidet.
%
%   Deja pasar solo texto conversacional corto: sin fences, sin JSON, sin
%   URLs y sin preambulos tipicos.  Si no pasa, el llamador usa la plantilla
%   determinista.
sanitizar_respuesta_llm(Texto0, Respuesta) :-
    catch(a_texto(Texto0, Texto1), _, fail),
    split_string(Texto1, "\n\r\t", " \n\r\t", Partes0),
    quitar_partes_vacias(Partes0, Partes),
    Partes \== [],
    atomics_to_string(Partes, " ", Texto2),
    string_codes(Texto2, Codes0),
    quitar_extremos(Codes0, [34, 39, 96, 42], Codes),
    string_codes(Texto3, Codes),
    normalize_space(string(Texto4), Texto3),
    Texto4 \== "",
    string_length(Texto4, Largo),
    Largo =< 400,
    string_lower(Texto4, Lower),
    \+ sub_string(Lower, _, _, _, "```"),
    \+ sub_string(Lower, _, _, _, "{"),
    \+ sub_string(Lower, _, _, _, "}"),
    \+ sub_string(Lower, _, _, _, "http://"),
    \+ sub_string(Lower, _, _, _, "https://"),
    \+ sub_string(Lower, _, _, _, "como modelo"),
    \+ sub_string(Lower, _, _, _, "as an ai"),
    Respuesta = Texto4.

% Helpers para leer decisiones del LLM sin lanzar existence_error.
a_texto(Texto, String) :-
    (   string(Texto) -> String = Texto
    ;   atom(Texto) -> atom_string(Texto, String)
    ;   number(Texto) -> number_string(Texto, String)
    ;   is_list(Texto) -> catch(string_codes(String, Texto), _, fail)
    ;   format(string(String), "~w", [Texto])
    ).

decision_valor(D, Clave, Default, Valor) :-
    (   is_dict(D), get_dict(Clave, D, V0)
    ->  (   V0 == null -> Valor = Default ; Valor = V0 )
    ;   Valor = Default
    ).

decision_texto(D, Clave, Default, Valor) :-
    (   is_dict(D), get_dict(Clave, D, V0), V0 \== null,
        catch(a_texto(V0, V), _, fail), V \== ""
    ->  Valor = V
    ;   Valor = Default
    ).

respuesta_decision(D, Default, Respuesta) :-
    decision_texto(D, respuesta, Default, Respuesta).

decision_accion(D, Accion) :-
    decision_texto(D, accion, "preguntar", Accion).

decision_intent(D, Intent) :-
    decision_texto(D, intent, "ambiguo", Intent).

%!  resolver_confirmacion(+Line, +Historia, -Decision) is det.
%
%   Resuelve sí/no de forma determinista.  El LLM se consulta solo cuando
%   la utterance completa no es un sí/no claro ni una ambiguedad explicita.
resolver_confirmacion(Line, Historia, D) :-
    acto_dialogo(Line, Acto),
    (   Acto == afirmacion
    ->  D = _{intent:"confirmar_si"},
        registrar_decision(confirmar_tramite, dcg, confirmar_si)
    ;   Acto == negacion
    ->  D = _{intent:"confirmar_no"},
        registrar_decision(confirmar_tramite, dcg, confirmar_no)
    ;   Acto == despedida
    ->  D = _{intent:"despedida"},
        registrar_decision(confirmar_tramite, dcg, despedida)
    ;   Acto == pausa
    ->  D = _{intent:"pausar_tramite"},
        registrar_decision(confirmar_tramite, dcg, pausar_tramite)
    ;   Acto == cancelacion
    ->  D = _{intent:"cancelar_tramite"},
        registrar_decision(confirmar_tramite, dcg, cancelar_tramite)
    ;   Acto == ambiguo
    ->  D = _{intent:"ambiguo"},
        registrar_decision(confirmar_tramite, dcg, ambiguo)
    ;   modo_nlu(rules)
    ->  D = _{intent:"ambiguo"},
        registrar_decision(confirmar_tramite, fallback, ambiguo)
    ;   catch(con_tiempo(resolver_intencion_pos_neg(Historia, R), Ms),
              Error,
              (   R = error(Error),
                  Ms = 0
              )),
        (   R = ok(D0)
        ->  decision_intent(D0, Intent),
            (   memberchk(Intent, ["confirmar_si","confirmar_no","despedida",
                                   "pausar_tramite","cancelar_tramite"])
            ->  D = _{intent:Intent},
                registrar_decision(confirmar_tramite, llm, Intent,
                                   _{latencia_ms:Ms})
            ;   D = _{intent:"ambiguo"},
                registrar_decision(confirmar_tramite, llm, ambiguo,
                                   _{latencia_ms:Ms})
            )
        ;   R = error(Motivo),
            reportar_llm_fallido(confirmacion, Motivo),
            D = _{intent:"ambiguo"},
            registrar_decision(confirmar_tramite, fallback, ambiguo,
                               _{latencia_ms:Ms})
        )
    ).


resolver_intencion_pos_neg(Historia, Resultado) :-
    format(string(Prompt),
           "El usuario respondió a una confirmación dentro de un trámite.\n\nDebes determinar si la intención es:\n- confirmar_si  (afirmación clara)\n   → ej: \"sí\", \"si\", \"dale\", \"ok\", \"confirmo\", \"adelante\", \"correcto\", \"claro que sí\"\n- confirmar_no  (rechazo claro)\n   → ej: \"no\", \"para nada\", \"no gracias\", \"mejor no\", \"otro\", \"equivocado\"\n- pausar_tramite (quiere dejarlo para después)\n   → ej: \"después\", \"más tarde\", \"lo dejamos para otro momento\"\n- cancelar_tramite (no quiere seguir con el trámite)\n   → ej: \"cancelar\", \"no quiero seguir\", \"me arrepentí\"\n- despedida     (el usuario se está despidiendo)\n   → ej: \"chau\", \"hasta luego\", \"nos vemos\", \"me voy\", \"gracias por todo\"\n- ambiguo       (no queda claro, responde con otra pregunta o duda)\n   → ej: \"no sé\", \"tal vez\", \"depende\", \"cuéntame más\", \"y qué implica\", o una pregunta\n\nRespondé SOLO en JSON, sin texto adicional:\n\n{\n  \"intent\": \"confirmar_si\" | \"confirmar_no\" | \"pausar_tramite\" | \"cancelar_tramite\" | \"despedida\" | \"ambiguo\"\n}", []),
    historial_para_llm(Historia, 8, Reciente),
    H2 = [system-Prompt|Reciente],
    llm_json(H2, confirmacion, Resultado).


resolver_intencion_cont(Historia, Resultado) :-
    format(string(Prompt),
           "El usuario está respondiendo durante la ejecución de un trámite.\n\nDeterminá la intención principal del usuario. Opciones válidas:\n\n- continuar          → está respondiendo el dato pedido o dando información solicitada\n   ej: \"mi cuit es 20-12345678-9\", \"sí, tengo turno\", \"es para la calle San Martín 123\"\n- pausar_tramite     → quiere hacerlo después, más tarde, pausar, retomar luego\n   ej: \"después\", \"más tarde\", \"lo dejo para luego\", \"pausa\", \"seguimos después\"\n- cancelar_tramite   → no quiere seguir con el trámite, quiere cancelar\n   ej: \"cancelar\", \"darse de baja\", \"no quiero seguir\", \"me arrepentí\", \"dejá así no más\"\n- despedida          → el usuario se está despidiendo\n   ej: \"chau\", \"hasta luego\", \"nos vemos\", \"me voy\", \"gracias por todo\"\n- ambiguo            → no es clara la intención (pregunta, duda, saludo, etc.)\n\nRespondé SOLO en JSON:\n\n{\n  \"intent\": \"continuar\" | \"pausar_tramite\" | \"cancelar_tramite\" | \"despedida\" | \"ambiguo\"\n}", []),
    historial_para_llm(Historia, 8, Reciente),
    H2 = [system-Prompt|Reciente],
    llm_json(H2, control, Resultado).


% ——————————————————————————————————————
% ChatGPT API integration
% ——————————————————————————————————————


call_llm_with_context(HistMsgs, Response) :-
    call_llm(HistMsgs, _{}, Response).

%!  call_llm(+HistMsgs, +Extra, -Response) is det.
%
%   Camino de texto libre (preguntas y repreguntas).  Comparte reintentos,
%   timeout y circuit breaker con llm_json/3.  Si el proveedor falla, lanza
%   error(llm_fallo(Motivo), _) para que el llamador use su respaldo
%   determinista.
call_llm(HistMsgs, Extra, Response) :-
    current_provider(Provider),
    llm_request(HistMsgs, Extra, JSONDICT),
    llm_llamar(Provider, JSONDICT, Resultado),
    (   Resultado = ok(Response)
    ->  true
    ;   Resultado = error(Motivo),
        throw(error(llm_fallo(Motivo), _))
    ).

% Variante historica usada por los tests del transporte: habilita el modo
% JSON en proveedores que lo soportan.
call_llm_json(HistMsgs, Response) :-
    call_llm(HistMsgs, _{response_format: _{type:"json_object"}}, Response).

%!  llm_json(+Historia, +Esquema, -Resultado) is det.
%
%   Contrato unico para las clasificaciones del LLM.  Resultado es
%   ok(Dict) con las claves obligatorias del esquema, o error(Motivo):
%     sin_provider | circuito_abierto(Provider) | transporte(Error)
%     llm_http_status(Status) | respuesta_invalida | respuesta_no_json
%     esquema_invalido(Esquema) | esquema_desconocido(Esquema)
%     excepcion(Error)
%   Nunca lanza ni propaga la excepcion del transporte.
llm_json(Historia, Esquema, Resultado) :-
    (   memberchk(Esquema, [busqueda, confirmacion, control])
    ->  catch(llm_json_1(Historia, Esquema, Resultado0), Error,
              Resultado0 = error(excepcion(Error))),
        Resultado = Resultado0
    ;   Resultado = error(esquema_desconocido(Esquema))
    ).

llm_json_1(Historia, Esquema, Resultado) :-
    (   current_provider(Provider), provider_data(Provider, _, _, _)
    ->  llm_request(Historia, _{response_format: _{type:"json_object"}}, JSONDICT),
        llm_llamar(Provider, JSONDICT, Llamada),
        (   Llamada = ok(Texto)
        ->  validar_respuesta_llm(Esquema, Texto, Resultado0),
            anotar_validacion_llm(Provider, Resultado0),
            Resultado = Resultado0
        ;   Llamada = error(Motivo),
            Resultado = error(Motivo)
        )
    ;   Resultado = error(sin_provider)
    ).

% Una respuesta 2xx con JSON invalido no pasa por llm_llamar como fallo:
% se cuenta aca para que llm_fallos refleje el resultado final.
anotar_validacion_llm(Provider, error(Motivo)) :-
    llm_error_de_formato(Motivo),
    !,
    observabilidad:inc_contador(llm_fallos),
    observabilidad:log_evento(llamada_llm,
                              _{provider:Provider,
                                categoria:json_invalido}).
anotar_validacion_llm(_, _).

llm_request(HistMsgs, Extra, JSONDICT) :-
    current_provider(Provider),
    provider_data(Provider, Model, _, _),
    build_json_dict(HistMsgs, Model, BaseDict),
    (   provider_json_mode(Provider)
    ->  put_dict(Extra, BaseDict, JSONDICT)
    ;   JSONDICT = BaseDict
    ).

provider_json_mode(mock).
provider_json_mode(openai).
provider_json_mode(deepseek).
provider_json_mode(gemini).
provider_json_mode(groq).

%!  llm_transporte(+Provider, +JSONDICT, -ReplyDict, -Status) is semidet.
%
%   Unico punto de salida HTTP hacia el LLM.  Si existe una clausula de
%   llm_transporte_hook/4, se usa en su lugar; asi los tests pueden simular
%   respuestas, timeouts y status HTTP sin red.
llm_transporte(Provider, JSONDICT, ReplyDict, Status) :-
    (   llm_transporte_hook(Provider, JSONDICT, ReplyDict, Status)
    ->  true
    ;   (   Provider == mock
        ->  throw(error(mock_sin_respuesta, _))
        ;   provider_data(Provider, _, EnvVarForKey, ApiUrl),
            getenv(EnvVarForKey, Key),
            llm_timeout(Segundos),
            http_post(ApiUrl,
                      json(JSONDICT),
                      ReplyDict,
                      [ authorization(bearer(Key)),
                        application/json,
                        timeout(Segundos),
                        status_code(Status)
                      ])
        )
    ).

% ——————————————————————————————————————
% Reintentos, backoff y circuit breaker (fase 2.2)
% ——————————————————————————————————————

%!  llm_llamar(+Provider, +JSONDICT, -Resultado) is det.
%
%   Resultado = ok(Texto) | error(Motivo).  Reintenta solo timeouts, 429 y
%   5xx, hasta CHITA_LLM_RETRIES veces (default 1) con espera exponencial
%   CHITA_LLM_BACKOFF_MS (default 500).  Si el proveedor acumula
%   CHITA_LLM_FAILS fallas dentro de CHITA_LLM_COOLDOWN segundos, las
%   llamadas devuelven error(circuito_abierto(Provider)) sin tocar la red.
llm_llamar(Provider, JSONDICT, Resultado) :-
    (   llm_circuito_abierto(Provider)
    ->  observabilidad:inc_contador(llm_circuito_abierto),
        observabilidad:log_evento(llamada_llm,
                                  _{provider:Provider,
                                    categoria:circuito_abierto}),
        Resultado = error(circuito_abierto(Provider))
    ;   llm_reintentos(Max),
        llm_intento(Provider, JSONDICT, 1, Max, Resultado0),
        (   Resultado0 = ok(_)
        ->  llm_registrar_exito(Provider),
            Resultado = Resultado0
        ;   observabilidad:inc_contador(llm_fallos),
            llm_registrar_falla(Provider),
            Resultado = Resultado0
        )
    ).

llm_intento(Provider, JSONDICT, Intento, Max, Resultado) :-
    (   catch(con_tiempo(
                  llm_llamada(Provider, JSONDICT, Resultado0), Ms0),
              Error,
              (   Resultado0 = error(transporte(Error)),
                  Ms0 = 0
              ))
    ->  Ms = Ms0
    ;   Resultado0 = error(respuesta_invalida),
        Ms = 0
    ),
    observabilidad:inc_contador(llm_llamadas),
    categoria_llamada(Resultado0, Categoria),
    observabilidad:log_evento(llamada_llm,
                              _{provider:Provider,
                                categoria:Categoria,
                                latencia_ms:Ms}),
    (   Resultado0 = error(Motivo),
        Intento =< Max,
        llm_reintentable_motivo(Motivo)
    ->  observabilidad:inc_contador(llm_reintentos),
        format(user_output, "⚠ LLM ~w intento ~w falló (~w); reintentando~n",
               [Provider, Intento, Motivo]),
        llm_espera_reintento(Intento),
        Intento1 is Intento + 1,
        llm_intento(Provider, JSONDICT, Intento1, Max, Resultado)
    ;   Resultado = Resultado0
    ).

%!  categoria_llamada(+Resultado, -Categoria) is det.
%
%   Normaliza el resultado de un intento para las metricas:
%   ok | timeout | http_4xx | http_5xx | json_invalido | circuito_abierto | error.
categoria_llamada(ok(_), ok) :-
    !.
categoria_llamada(error(transporte(Error)), timeout) :-
    es_timeout(Error),
    !.
categoria_llamada(error(llm_http_status(Status)), Categoria) :-
    !,
    (   Status >= 500
    ->  Categoria = http_5xx
    ;   Categoria = http_4xx
    ).
categoria_llamada(error(respuesta_invalida), json_invalido) :-
    !.
categoria_llamada(error(respuesta_no_json), json_invalido) :-
    !.
categoria_llamada(error(esquema_invalido(_)), json_invalido) :-
    !.
categoria_llamada(error(circuito_abierto(_)), circuito_abierto) :-
    !.
categoria_llamada(_, error).

es_timeout(error(timeout_error(_, _), _)) :-
    !.
es_timeout(timeout_error(_, _)).

llm_llamada(Provider, JSONDICT, Resultado) :-
    llm_transporte(Provider, JSONDICT, ReplyDict, Status),
    (   Status >= 200, Status < 300
    ->  (   llm_extraer_respuesta(ReplyDict, Texto)
        ->  Resultado = ok(Texto)
        ;   Resultado = error(respuesta_invalida)
        )
    ;   Resultado = error(llm_http_status(Status))
    ).

% Solo se reintentan fallas transitorias.  Un 4xx distinto de 429 no se
% reintenta porque la peticion esta mal formada.
llm_reintentable_motivo(transporte(Error)) :-
    (   Error = error(timeout_error(_, _), _)
    ;   Error = timeout_error(_, _)
    ).
llm_reintentable_motivo(llm_http_status(Status)) :-
    (   Status == 429
    ;   Status >= 500
    ).

llm_espera_reintento(Intento) :-
    llm_backoff_ms(Base),
    Espera is Base * (2 ** (Intento - 1)),
    (   Espera > 0
    ->  sleep(Espera / 1000)
    ;   true
    ).

%!  llm_reiniciar_circuito is det.
%
%   Limpia las fallas registradas (tests y recuperacion manual).
llm_reiniciar_circuito :-
    retractall(llm_falla(_, _)).

llm_circuito_abierto(Provider) :-
    llm_fails(Max),
    llm_cooldown(Cooldown),
    get_time(Now),
    findall(T, (llm_falla(Provider, T), Now - T < Cooldown), Fallas),
    length(Fallas, Cantidad),
    Cantidad >= Max.

llm_registrar_exito(Provider) :-
    retractall(llm_falla(Provider, _)).

llm_registrar_falla(Provider) :-
    get_time(Now),
    assertz(llm_falla(Provider, Now)),
    llm_cooldown(Cooldown),
    Limite is Now - Cooldown,
    findall(T, (llm_falla(Provider, T), T < Limite), Viejas),
    forall(member(T, Viejas), retract(llm_falla(Provider, T))).

% Configuracion por entorno.  Valores invalidos caen al default.
llm_timeout(N) :- env_entero('CHITA_LLM_TIMEOUT', 15, 1, N).
llm_reintentos(N) :- env_entero('CHITA_LLM_RETRIES', 1, 0, N).
llm_backoff_ms(N) :- env_entero('CHITA_LLM_BACKOFF_MS', 500, 0, N).
llm_fails(N) :- env_entero('CHITA_LLM_FAILS', 3, 1, N).
llm_cooldown(N) :- env_entero('CHITA_LLM_COOLDOWN', 60, 1, N).
llm_max_tokens(N) :- env_entero('CHITA_LLM_MAX_TOKENS', 300, 1, N).

env_entero(Nombre, Default, Min, Valor) :-
    (   getenv(Nombre, Texto),
        Texto \== '',
        catch(a_entero(Texto, V0), _, fail),
        V0 >= Min
    ->  Valor = V0
    ;   Valor = Default
    ).

% ——————————————————————————————————————
% Validacion de esquemas
% ——————————————————————————————————————

%!  validar_respuesta_llm(+Esquema, +Texto, -Resultado) is det.
validar_respuesta_llm(Esquema, Texto, Resultado) :-
    (   normalizarjson(Texto, R),
        catch(atom_json_dict(R, Dict, []), _, fail),
        is_dict(Dict)
    ->  (   validar_esquema_llm(Esquema, Dict)
        ->  Resultado = ok(Dict)
        ;   Resultado = error(esquema_invalido(Esquema))
        )
    ;   Resultado = error(respuesta_no_json)
    ).

validar_esquema_llm(busqueda, D) :-
    llm_texto_obligatorio(D, accion, Accion),
    memberchk(Accion, ["retomar_pendiente", "iniciar_nuevo", "preguntar",
                       "despedida", "error"]).
validar_esquema_llm(confirmacion, D) :-
    llm_texto_obligatorio(D, intent, Intent),
    memberchk(Intent, ["confirmar_si", "confirmar_no", "pausar_tramite",
                       "cancelar_tramite", "despedida", "ambiguo"]).
validar_esquema_llm(control, D) :-
    llm_texto_obligatorio(D, intent, Intent),
    memberchk(Intent, ["continuar", "pausar_tramite", "cancelar_tramite",
                       "despedida", "ambiguo"]).

llm_texto_obligatorio(D, Clave, Valor) :-
    is_dict(D),
    catch(get_dict(Clave, D, V0), _, fail),
    V0 \== null,
    catch(a_texto(V0, V), _, fail),
    V \== "",
    Valor = V.

llm_error_de_formato(respuesta_no_json).
llm_error_de_formato(esquema_invalido(_)).

reportar_llm_fallido(Contexto, Motivo) :-
    format(user_output, "❌ LLM ~w: ~w~n", [Contexto, Motivo]).

llm_extraer_respuesta(ReplyDict0, Response) :-
    (   is_dict(ReplyDict0)
    ->  Dict = ReplyDict0
    ;   (   string(ReplyDict0) -> Texto = ReplyDict0
        ;   atom(ReplyDict0) -> Texto = ReplyDict0
        ;   % http_post/4 con la opcion application/json devuelve json(Term).
            catch(atom_json_term(Texto, ReplyDict0, [as(string)]), _, fail)
        ),
        catch(atom_json_dict(Texto, Dict0, []), _, fail),
        Dict = Dict0
    ),
    get_dict(choices, Dict, [Choice|_]),
    get_dict(message, Choice, Message),
    get_dict(content, Message, Content0),
    Content0 \== null,
    catch(a_texto(Content0, Content), _, fail),
    Content \== "",
    Response = Content.




build_json_dict(Msgs, Model, _{
                    model: Model,
                    messages: MessagesList,
                    max_tokens: MaxTokens
}) :-
    llm_max_tokens(MaxTokens),
    maplist(to_message_obj, Msgs, MessagesList).


to_message_obj(Role-Text, _{role:SRole, content:Text}) :-
    atom_string(Role, SRole).



% ——————————————————————————————————————
% Generación de pregunta desde flujo
% ——————————————————————————————————————

%!  generar_pregunta_chatgpt(+Contexto, +Paso, -Pregunta) is det.
%
%   En modo llm (o hybrid con CHITA_PREGUNTAS_LLM=1) usa el LLM con cache.
%   En el resto de los casos la pregunta es determinista.
generar_pregunta_chatgpt(Contexto, Paso, Pregunta) :-
    (   preguntas_llm_habilitadas
    ->  generar_pregunta_con_cache(Contexto, Paso, Pregunta)
    ;   pregunta_deterministica(Paso, Pregunta),
        Paso = paso(Codigo, _, _, _, _),
        registrar_decision(pregunta, plantilla, Codigo)
    ).

generar_pregunta_con_cache(Contexto, Paso, Pregunta) :-
    Tramite = Contexto.tramite,
    tramite_codigo_nombre_descripcion_motor(Tramite, Nombre, _, _),
    Paso = paso(Codigo, NombreCampo, Caption, Tipo, Opciones),
    pregunta_cache_version(Version),
    (   pregunta_cache(Version, Tramite, Codigo, Cacheada),
        sanitizar_pregunta(Cacheada, Pregunta)
    ->  registrar_decision(pregunta, cache, Codigo)
    ;   observabilidad:inc_contador(cache_miss),
        retractall(pregunta_cache(Version, Tramite, Codigo, _)),
        (   catch(con_tiempo(
                      generar_pregunta_llm(Nombre, NombreCampo, Caption, Tipo,
                                           Opciones, Generada),
                      Ms),
                  Error,
                  (   format(user_output, "❌ Error generando pregunta para ~w/~w: ~w~n",
                             [Tramite, Codigo, Error]),
                      Ms = 0,
                      fail
                  ))
        ->  Pregunta = Generada,
            assertz(pregunta_cache(Version, Tramite, Codigo, Pregunta)),
            registrar_decision(pregunta, llm, Codigo, _{latencia_ms:Ms})
        ;   pregunta_deterministica(Paso, Pregunta),
            registrar_decision(pregunta, plantilla, Codigo)
        )
    ).

generar_pregunta_llm(Nombre, NombreCampo, Caption, Tipo, Opciones, Pregunta) :-
    (   is_list(Opciones), Opciones \== []
    ->  opciones_legibles(Opciones, TextoOpciones),
        format(string(Texto), " Por favor incluí en la pregunta estas opciones de respuesta: ~s", [TextoOpciones])
    ;   Texto = ""
    ),
    atomic_list_concat([
                           "Genera una pregunta clara y amable para pedir al usuario un dato dentro del trámite: ",
                           Nombre, ".\n\n",
                           "Nombre del campo: ", NombreCampo, "\n",
                           "Tipo de dato: ", Tipo, "\n",
                           "Descripción o título: ", Caption, "\n",
                           "Opciones: ", Texto, "\n\n",
                           "Devolvé solo la pregunta, sin explicaciones ni markdown."
                       ], PromptChars),
    atom_string(PromptChars, Prompt),
    call_llm_with_context([user-Prompt], Generada0),
    sanitizar_pregunta(Generada0, Pregunta).

% Pregunta determinista de respaldo.  Se usa cuando el LLM falla o
% devuelve algo que no parece una pregunta.
pregunta_deterministica(Paso, Pregunta) :-
    Paso = paso(_, NombreCampo, Caption, Tipo, Opciones),
    texto_base(Caption, NombreCampo, Base),
    detalle_por_tipo(Tipo, Opciones, Detalle),
    (   Base == ""
    ->  format(string(Pregunta), "¿Podés indicar el dato? ~s", [Detalle])
    ;   format(string(Pregunta), "~s ~s", [Base, Detalle])
    ).

repregunta_deterministica(Paso, Pregunta) :-
    pregunta_deterministica(Paso, Base),
    format(string(Pregunta), "No pude interpretar tu respuesta. ~s", [Base]).

texto_base(Caption, NombreCampo, Base) :-
    (   Caption \== null, Caption \== "",
        catch(a_texto(Caption, C), _, fail), C \== ""
    ->  Base = C
    ;   NombreCampo \== null,
        catch(a_texto(NombreCampo, Base0), _, fail),
        Base0 \== ""
    ->  Base = Base0
    ;   Base = ""
    ).

detalle_por_tipo(Tipo0, Opciones, Detalle) :-
    (   catch(a_texto(Tipo0, Tipo), _, fail) -> true ; Tipo = "texto" ),
    (   Tipo == "numero" -> Detalle = "Respondé solo con números."
    ;   Tipo == "fecha" -> Detalle = "Indicá la fecha con formato DD/MM/AAAA."
    ;   Tipo == "booleano" -> Detalle = "Respondé «sí» o «no»."
    ;   is_list(Opciones), Opciones \== [] ->
        opciones_legibles(Opciones, TextoOpciones),
        format(string(Detalle), "Elegí una opción: ~s.", [TextoOpciones])
    ;   Detalle = "Contame el dato con tus palabras."
    ).

opciones_legibles(Opciones, Texto) :-
    findall(Etiqueta,
            (   member(O, Opciones),
                etiqueta_opcion(O, Etiqueta0),
                catch(a_texto(Etiqueta0, Etiqueta), _, fail),
                Etiqueta \== ""
            ),
            Etiquetas),
    (   Etiquetas == []
    ->  Texto = "(opciones disponibles)"
    ;   atomic_list_concat(Etiquetas, ", ", Texto)
    ).

etiqueta_opcion(opcion(Valor, Etiqueta), Elegida) :-
    !,
    (   Etiqueta \== "", Etiqueta \== null -> Elegida = Etiqueta
    ;   Elegida = Valor
    ).
etiqueta_opcion(Valor, Valor).

%!  sanitizar_pregunta(+Texto, -Pregunta) is semidet.
%
%   Descarta preámbulos y markdown típicos de los LLM.  Si no pasa el
%   filtro, el llamador usa la plantilla determinista.
sanitizar_pregunta(Texto0, Pregunta) :-
    catch(a_texto(Texto0, Texto1), _, fail),
    split_string(Texto1, "\n\r\t", " \n\r\t", Partes0),
    quitar_partes_vacias(Partes0, Partes),
    Partes \== [],
    atomics_to_string(Partes, " ", Texto2),
    quitar_prefijo(Texto2, "Pregunta:", Texto3),
    quitar_prefijo(Texto3, "Respuesta:", Texto4),
    string_codes(Texto4, Codes0),
    quitar_extremos(Codes0, [34, 39, 96, 42], Codes),
    string_codes(Texto5, Codes),
    split_string(Texto5, "\n\r\t", " \n\r\t", Partes2),
    quitar_partes_vacias(Partes2, Partes3),
    Partes3 \== [],
    atomics_to_string(Partes3, " ", Pregunta),
    Pregunta \== "",
    string_length(Pregunta, Largo),
    Largo =< 600,
    string_lower(Pregunta, Lower),
    \+ sub_string(Lower, _, _, _, "```"),
    \+ (   member(Frase, ["claro, aqui", "claro, aquí", "aqui tienes", "aquí tienes",
                          "aqui esta", "aquí está", "la pregunta es",
                          "**opción", "**opcion", "opción 1", "opción 2", "opción 3",
                          "opcion 1", "opcion 2", "opcion 3",
                          "como modelo", "como asistente",
                          "lo siento", "no puedo ayudar"]),
           sub_string(Lower, _, _, _, Frase)
       ).

quitar_partes_vacias([], []).
quitar_partes_vacias([""|Resto], Limpio) :-
    !,
    quitar_partes_vacias(Resto, Limpio).
quitar_partes_vacias([Parte|Resto], [Parte|Limpio]) :-
    quitar_partes_vacias(Resto, Limpio).

quitar_prefijo(Texto, Prefijo, Resto) :-
    string_lower(Texto, Lower),
    string_lower(Prefijo, PrefijoLower),
    (   sub_string(Lower, 0, _, _, PrefijoLower)
    ->  string_length(PrefijoLower, N),
        sub_string(Texto, N, _, 0, Resto0),
        split_string(Resto0, "", " ", [Resto])
    ;   Resto = Texto
    ).

quitar_extremos([C|Resto], Chars, Limpio) :-
    memberchk(C, Chars),
    !,
    quitar_extremos(Resto, Chars, Limpio).
quitar_extremos(Codes, Chars, Limpio) :-
    reverse(Codes, Rev0),
    quitar_extremos_rev(Rev0, Chars, Rev),
    reverse(Rev, Limpio).

quitar_extremos_rev([C|Resto], Chars, Limpio) :-
    memberchk(C, Chars),
    !,
    quitar_extremos_rev(Resto, Chars, Limpio).
quitar_extremos_rev(Codes, _, Codes).

generar_repregunta_chatgpt(Contexto, Paso, Pregunta) :-
    Tramite = Contexto.tramite,
    tramite_codigo_nombre_descripcion_motor(Tramite, Nombre, _, _),
    Paso = paso(_Codigo, NombreCampo, Caption, Tipo, Opciones),
    ( Opciones \== [] -> format(string(Texto), " Por favor incluir en la pregunta estas opciones de respuesta ~w, opcion(X,Y) significa si el usuario selecciona Y responder X", [Opciones]) ; Texto = "" ),
    atomic_list_concat([
                           "Por favor reformular una pregunta clara y amable para pedir al usuario un dato dentro del trámite:",
                           Nombre, ".\n\n",
                           "Nombre del campo: ", NombreCampo, "\n",
                           "Tipo de dato: ", Tipo, "\n",
                           "Descripción o título: ", Caption, "\n\n",
                           "Pregunta:", Texto, "Enfatizando que la respuesta debe ser del tipo correcto."
                       ], PromptChars), atom_string(PromptChars, Prompt),
    catch(
        (
            call_llm_with_context([user-Prompt], Pregunta)

        ),
        _Error,
        (
            Pregunta = Caption
        )
    ).



% ——————————————————————————————————————
% CACHE
% ——————————————————————————————————————



pregunta_cache_version(2).

%!  cache_file(-Archivo) is det.
%
%   Archivo de cache de preguntas.  CHITA_CACHE_FILE permite a los tests usar
%   un archivo temporal; en produccion sigue siendo pregunta_cache.pl.
cache_file(Archivo) :-
    (   getenv('CHITA_CACHE_FILE', Valor),
        Valor \== ''
    ->  Archivo = Valor
    ;   Archivo = 'pregunta_cache.pl'
    ).

guardar_preguntas_cache :-
    cache_file(Archivo),
    atom_concat(Archivo, '.tmp', Tmp),
    (   catch(escribir_cache_temporal(Tmp), Error1,
              (   format(user_output, "❌ Error guardando caché de preguntas: ~w~n", [Error1]),
                  catch(delete_file(Tmp), _, true),
                  fail
              ))
    ->  catch(rename_file(Tmp, Archivo), Error2,
              (   format(user_output, "❌ Error renombrando caché de preguntas: ~w~n", [Error2]),
                  catch(delete_file(Tmp), _, true)
              ))
    ;   true
    ).

escribir_cache_temporal(Tmp) :-
    pregunta_cache_version(V),
    findall(pregunta_cache(V, T, C, P), pregunta_cache(V, T, C, P), List),
    setup_call_cleanup(
        open(Tmp, write, S, [encoding(utf8)]),
        portray_clauses(List, S),
        close(S)
    ).

portray_clauses([], _).
portray_clauses([C|List], S) :-
    portray_clause(S, C),
    portray_clauses(List, S).


cargar_preguntas_cache :-
    cache_file(Archivo),
    (   exists_file(Archivo)
    ->  catch(cargar_cache_archivo(Archivo), Error,
              format(user_output, "⚠️ No se pudo cargar ~w: ~w~n", [Archivo, Error]))
    ;   true
    ).

cargar_cache_archivo(Archivo) :-
    setup_call_cleanup(
        open(Archivo, read, S, [encoding(utf8)]),
        leer_cache(S, Archivo),
        close(S)
    ).

leer_cache(S, Archivo) :-
    catch(read(S, T), Error,
          (   format(user_output, "⚠️ Entrada inválida en ~w: ~w~n", [Archivo, Error]),
              T = end_of_file
          )),
    (   T == end_of_file
    ->  true
    ;   (   T = pregunta_cache(V, Tram, Cod, Preg),
            pregunta_cache_version(V),
            sanitizar_pregunta(Preg, PreguntaLimpia)
        ->  assertz(pregunta_cache(V, Tram, Cod, PreguntaLimpia))
        ;   true
        ),
        leer_cache(S, Archivo)
    ).

