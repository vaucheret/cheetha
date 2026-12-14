:- use_module(library(plunit)).
:- use_module(library(streams), [with_output_to/3]).
:- use_module(library(uuid)).
:- use_module('test_support.pl').

/** <module> Tests de observabilidad (fase 2.3).

Cubren los contadores en memoria, el snapshot de metricas/1, el formato JSON
de una linea por evento, con_tiempo/2 y la instrumentacion de las decisiones
de dialogo y de las llamadas al LLM.
*/

% ——————————————————————————————————————
% Helpers
% ——————————————————————————————————————

%!  capturar_metricas(:Goal, -Dicts) is det.
%
%   Ejecuta Goal capturando user_output (las metricas van ahi, nunca a
%   current_output: en los workers HTTP ese stream es la respuesta) y
%   devuelve los dicts de todas las lineas [METRICA] emitidas.
capturar_metricas(Goal, Dicts) :-
    with_output_to(string(Salida), Goal, [capture([user_output])]),
    split_string(Salida, "\n", " ", Lineas0),
    exclude(==(""), Lineas0, Lineas),
    include(es_linea_metrica, Lineas, Metricas),
    maplist(linea_a_dict, Metricas, Dicts).

%!  archivo_temporal(-Archivo) is det.
archivo_temporal(Archivo) :-
    (   getenv('TMPDIR', Base),
        Base \== ''
    ->  true
    ;   Base = '/tmp'
    ),
    uuid(U),
    atomic_list_concat([Base, '/chita-obs-', U, '.log'], Archivo).

es_linea_metrica(Linea) :-
    sub_string(Linea, 0, 10, _, "[METRICA] ").

linea_a_dict(Linea, Dict) :-
    sub_string(Linea, 10, _, 0, Json),
    atom_json_dict(Json, Dict, []).

evento_con(Fuente, Fase, Dicts) :-
    member(D, Dicts),
    D.evento == "decision",
    D.fuente == Fuente,
    D.fase == Fase.

% ——————————————————————————————————————
% Contadores y snapshot
% ——————————————————————————————————————

:- begin_tests(observabilidad).

test(contadores_suman, [setup(observabilidad:reiniciar),
                        cleanup(observabilidad:reiniciar)]) :-
    observabilidad:inc_contador(foo),
    observabilidad:inc_contador(foo, 2),
    observabilidad:metricas(S),
    S.foo == 3,
    S.turnos == 0,
    S.llm_llamadas == 0,
    get_dict(ts, S, Ts),
    string(Ts),
    !.

test(snapshot_incluye_conocidas, [setup(observabilidad:reiniciar),
                                  cleanup(observabilidad:reiniciar)]) :-
    observabilidad:metricas(S),
    forall(member(Clave, [turnos, llm_llamadas, llm_fallos, llm_reintentos,
                          llm_circuito_abierto, nlu_dcg, nlu_llm,
                          nlu_fallback, cache_hit, cache_miss,
                          preguntas_plantilla, errores_fase]),
           get_dict(Clave, S, 0)),
    !.

test(reiniciar_limpia_contadores, [setup(observabilidad:reiniciar),
                                   cleanup(observabilidad:reiniciar)]) :-
    observabilidad:inc_contador(turnos, 7),
    observabilidad:inc_contador(foo),
    observabilidad:reiniciar,
    observabilidad:metricas(S),
    S.turnos == 0,
    \+ get_dict(foo, S, _),
    !.

% ——————————————————————————————————————
% Formato JSON
% ——————————————————————————————————————

test(log_decision_emite_json, [setup(observabilidad:reiniciar),
                               cleanup(observabilidad:reiniciar)]) :-
    capturar_metricas(
        observabilidad:log_decision(buscar_tramite, dcg, iniciar_nuevo,
                                    _{latencia_ms:3}),
        [D]),
    D.evento == "decision",
    D.fase == "buscar_tramite",
    D.fuente == "dcg",
    D.accion == "iniciar_nuevo",
    D.latencia_ms == 3,
    get_dict(ts, D, Ts),
    string(Ts),
    !.

test(log_evento_y_error, [setup(observabilidad:reiniciar),
                          cleanup(observabilidad:reiniciar)]) :-
    capturar_metricas(
        (   observabilidad:log_evento(llamada_llm,
                                      _{provider:mock, categoria:ok}),
            observabilidad:log_error("/chat", error(boom))
        ),
        [Evento, Error]),
    Evento.evento == "llamada_llm",
    Evento.provider == "mock",
    Evento.categoria == "ok",
    Error.evento == "error",
    Error.contexto == "/chat",
    Error.error == "error(boom)",
    !.

test(metrica_no_usa_current_output, [setup(observabilidad:reiniciar),
                                     cleanup(observabilidad:reiniciar)]) :-
    % Regresion fase 2.3: en los workers HTTP, current_output es el stream
    % de la respuesta al cliente.  Si una metrica va ahi, SWI devuelve 500
    % ("Illegal HTTP parameter: [METRICA] ...").  Se apunta current_output
    % a un archivo vacio y se verifica que nada llegue ahi.
    archivo_temporal(Archivo),
    setup_call_cleanup(
        open(Archivo, write, Sink),
        (   set_output(Sink),
            observabilidad:log_evento(prueba, _{})
        ),
        (   set_output(user_output),
            close(Sink),
            read_file_to_string(Archivo, Contenido, []),
            delete_file(Archivo)
        )),
    Contenido == "",
    !.

% ——————————————————————————————————————
% con_tiempo/2
% ——————————————————————————————————————

test(con_tiempo_mide_exito, [setup(observabilidad:reiniciar),
                             cleanup(observabilidad:reiniciar)]) :-
    observabilidad:con_tiempo(sleep(0.01), Ms),
    integer(Ms),
    Ms >= 5,
    !.

test(con_tiempo_falla_si_goal_falla, [setup(observabilidad:reiniciar),
                                      cleanup(observabilidad:reiniciar)]) :-
    \+ observabilidad:con_tiempo(fail, _),
    !.

test(con_tiempo_propaga_excepcion, [setup(observabilidad:reiniciar),
                                    cleanup(observabilidad:reiniciar)]) :-
    catch((   observabilidad:con_tiempo(throw(boom), _),
              fail
          ),
          boom,
          true),
    !.

% ——————————————————————————————————————
% Opt-in de GET /metricas
% ——————————————————————————————————————

test(metricas_deshabilitadas_por_default,
     [setup(test_support:setup_harness),
      cleanup(test_support:teardown_harness)]) :-
    \+ observabilidad:habilitadas,
    !.

test(metricas_habilitadas_con_env,
     [setup(test_support:setup_harness),
      cleanup(test_support:teardown_harness)]) :-
    setenv('CHITA_METRICAS', '1'),
    observabilidad:habilitadas,
    !.

test(metricas_otro_valor_no_habilita,
     [setup(test_support:setup_harness),
      cleanup(test_support:teardown_harness)]) :-
    setenv('CHITA_METRICAS', 'yes'),
    \+ observabilidad:habilitadas,
    !.

% ——————————————————————————————————————
% Instrumentacion del dialogo
% ——————————————————————————————————————

test(turno_registra_decision_dcg,
     [setup(test_support:setup_harness),
      cleanup(test_support:teardown_harness)]) :-
    test_support:usuario_test(UserID),
    capturar_metricas(
        test_support:turno_crudo(UserID, "quiero la licencia de conducir", _),
        Dicts),
    observabilidad:metricas(S),
    S.turnos == 1,
    S.nlu_dcg >= 1,
    evento_con("dcg", "buscar_tramite", Dicts),
    !.

test(turno_registra_pregunta_plantilla,
     [setup(test_support:setup_harness),
      cleanup(test_support:teardown_harness)]) :-
    Contexto = _{tramite:101},
    Paso = paso("dni", "DNI", "Ingresá tu DNI", "numero", []),
    capturar_metricas(
        chatbot:generar_pregunta_chatgpt(Contexto, Paso, Pregunta),
        Dicts),
    Pregunta \== "",
    evento_con("plantilla", "pregunta", Dicts),
    observabilidad:metricas(S),
    S.preguntas_plantilla == 1,
    S.cache_hit == 0,
    !.

test(pregunta_llm_y_cache,
     [setup(test_support:setup_harness),
      cleanup(test_support:teardown_harness)]) :-
    setenv('CHITA_NLU_MODE', 'hybrid'),
    setenv('CHITA_PREGUNTAS_LLM', '1'),
    test_support:mock_llm_encolar(texto("¿Cuál es tu DNI?")),
    Contexto = _{tramite:101},
    Paso = paso("dni", "DNI", "Ingresá tu DNI", "numero", []),
    capturar_metricas(
        chatbot:generar_pregunta_chatgpt(Contexto, Paso, P1),
        Dicts1),
    P1 == "¿Cuál es tu DNI?",
    evento_con("llm", "pregunta", Dicts1),
    capturar_metricas(
        chatbot:generar_pregunta_chatgpt(Contexto, Paso, P2),
        Dicts2),
    P2 == P1,
    evento_con("cache", "pregunta", Dicts2),
    observabilidad:metricas(S),
    S.cache_miss == 1,
    S.cache_hit == 1,
    S.preguntas_plantilla == 0,
    !.

test(confirmacion_llm_registra_metrica,
     [setup(test_support:setup_harness),
      cleanup(test_support:teardown_harness)]) :-
    setenv('CHITA_NLU_MODE', 'hybrid'),
    test_support:mock_llm_encolar(json(_{intent:"confirmar_si"})),
    capturar_metricas(
        chatbot:resolver_confirmacion("obvio que me parece bárbaro", [], D),
        Dicts),
    D.intent == "confirmar_si",
    evento_con("llm", "confirmar_tramite", Dicts),
    observabilidad:metricas(S),
    S.nlu_llm == 1,
    !.

test(confirmacion_fallback_por_falla_llm,
     [setup(test_support:setup_harness),
      cleanup(test_support:teardown_harness)]) :-
    setenv('CHITA_NLU_MODE', 'hybrid'),
    test_support:mock_llm_encolar(error(boom)),
    capturar_metricas(
        chatbot:resolver_confirmacion("obvio que me parece bárbaro", [], D),
        Dicts),
    D.intent == "ambiguo",
    evento_con("fallback", "confirmar_tramite", Dicts),
    observabilidad:metricas(S),
    S.nlu_fallback == 1,
    S.llm_llamadas == 1,
    S.llm_fallos == 1,
    !.

test(control_llm_registra_metrica,
     [setup(test_support:setup_harness),
      cleanup(test_support:teardown_harness)]) :-
    setenv('CHITA_NLU_MODE', 'hybrid'),
    test_support:mock_llm_encolar(json(_{intent:"pausar_tramite"})),
    capturar_metricas(
        chatbot:resolver_control_paso(
            "prefiero retomarlo cuando tenga todos los papeles", [], D),
        Dicts),
    D == pausa,
    evento_con("llm", "ejecutar_tramite", Dicts),
    observabilidad:metricas(S),
    S.nlu_llm == 1,
    !.

% ——————————————————————————————————————
% Instrumentacion del LLM
% ——————————————————————————————————————

test(categoria_llamada, [setup(observabilidad:reiniciar),
                         cleanup(observabilidad:reiniciar)]) :-
    chatbot:categoria_llamada(ok("texto"), ok),
    chatbot:categoria_llamada(error(transporte(timeout_error(a, b))), timeout),
    chatbot:categoria_llamada(error(llm_http_status(429)), http_4xx),
    chatbot:categoria_llamada(error(llm_http_status(503)), http_5xx),
    chatbot:categoria_llamada(error(respuesta_invalida), json_invalido),
    chatbot:categoria_llamada(error(esquema_invalido(busqueda)), json_invalido),
    chatbot:categoria_llamada(error(circuito_abierto(mock)), circuito_abierto),
    chatbot:categoria_llamada(error(sin_provider), error),
    !.

test(llm_ok_registra_llamada,
     [setup(test_support:setup_harness),
      cleanup(test_support:teardown_harness)]) :-
    test_support:mock_llm_encolar(json(_{accion:"preguntar"})),
    capturar_metricas(
        chatbot:llm_json([user-"hola"], busqueda, ok(_)),
        Dicts),
    member(Evento, Dicts),
    Evento.evento == "llamada_llm",
    Evento.provider == "mock",
    Evento.categoria == "ok",
    get_dict(latencia_ms, Evento, _),
    observabilidad:metricas(S),
    S.llm_llamadas == 1,
    S.llm_fallos == 0,
    !.

test(llm_reintento_registra_metrica,
     [setup(test_support:setup_harness),
      cleanup(test_support:teardown_harness)]) :-
    setenv('CHITA_LLM_RETRIES', '1'),
    test_support:mock_llm_encolar_lista(
        [timeout, json(_{accion:"preguntar"})]),
    capturar_metricas(
        chatbot:llm_json([user-"hola"], busqueda, ok(_)),
        Dicts),
    member(Timeout, Dicts),
    Timeout.evento == "llamada_llm",
    Timeout.categoria == "timeout",
    observabilidad:metricas(S),
    S.llm_llamadas == 2,
    S.llm_reintentos == 1,
    S.llm_fallos == 0,
    !.

test(llm_json_invalido_cuenta_fallo,
     [setup(test_support:setup_harness),
      cleanup(test_support:teardown_harness)]) :-
    test_support:mock_llm_encolar(texto("no es json")),
    capturar_metricas(
        chatbot:llm_json([user-"hola"], busqueda, R),
        Dicts),
    R == error(respuesta_no_json),
    member(Invalido, Dicts),
    Invalido.evento == "llamada_llm",
    Invalido.categoria == "json_invalido",
    observabilidad:metricas(S),
    S.llm_llamadas == 1,
    S.llm_fallos == 1,
    !.

test(llm_circuito_abierto_registra_metrica,
     [setup(test_support:setup_harness),
      cleanup(test_support:teardown_harness)]) :-
    setenv('CHITA_LLM_FAILS', '1'),
    test_support:mock_llm_encolar(http(500, texto("error"))),
    chatbot:llm_json([user-"uno"], busqueda, R1),
    R1 == error(llm_http_status(500)),
    capturar_metricas(
        chatbot:llm_json([user-"dos"], busqueda, R2),
        Dicts),
    R2 == error(circuito_abierto(mock)),
    member(Abierto, Dicts),
    Abierto.evento == "llamada_llm",
    Abierto.categoria == "circuito_abierto",
    observabilidad:metricas(S),
    S.llm_circuito_abierto == 1,
    S.llm_llamadas == 1,
    S.llm_fallos == 1,
    !.

:- end_tests(observabilidad).
