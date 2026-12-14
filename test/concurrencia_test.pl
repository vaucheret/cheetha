:- use_module(library(plunit)).
:- use_module('test_support.pl').

/** <module> Tests de robustez y concurrencia (fase 2.4).

Cubren el mutex por usuario, el historial acotado, la tolerancia a fallas de
exportacion, los validadores HTTP y las acciones de notificacion sin HTTP.
*/

% ——————————————————————————————————————
% Helpers
% ——————————————————————————————————————

iniciar_licencia_concurrencia :-
    test_support:turno("quiero la licencia de conducir", _),
    test_support:turno("sí", _),
    test_support:turno("sí", _).

hilo_ok(Id) :-
    thread_join(Id, Estado),
    Estado == true.

contexto_espera(TramiteID, Contexto) :-
    Contexto = _{canal:whatsapp, tramite:101, tramiteid:TramiteID, historia:[]}.

variable_dni(_{codigo:"1", clase:1, label:"DNI", listaquery:[]}).

mensaje_accion1(VariablesPedidas, Mensaje) :-
    Mensaje = _{'Accion':1,
                'TopicoKafkaEE':"tramitesPrueba",
                'URLKafkaEE':"localhost:9092",
                'TopicoKafkaMotor':"tramitesAsincronicos",
                'URLKafkaMotor':"localhost:9092",
                'InstanciaTramite':0,
                'InstanciaStep':0,
                'CodigoStep':0,
                'VariablesPedidas':VariablesPedidas}.

mensaje_accion2(Link, Mensaje) :-
    Mensaje = _{'Accion':2, 'Link':Link}.

mensaje_accion4(Variables, Mensaje) :-
    Mensaje = _{'Accion':4, 'Excepcion':"", 'Variables':Variables}.

iniciar_espera(UserID, TramiteID) :-
    contexto_espera(TramiteID, Contexto),
    persistencia:assert_tramite_en_espera(UserID, 101, TramiteID, Contexto).

:- begin_tests(concurrencia).

% ——————————————————————————————————————
% Mutex y turnos concurrentes
% ——————————————————————————————————————

test(mutex_serializa_lectura_modificacion,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    test_support:contador_concurrente(4, 25),
    test_support:contador_valor(V),
    V == 100,
    !.

test(turnos_concurrentes_no_duplican_estado,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    test_support:usuario_test(UserID),
    forall(between(1, 6, _),
           test_support:encolar_hook_dialogo(sleep(0.05))),
    findall(Id,
            (   between(1, 6, _),
                thread_create(test_support:turno_crudo(UserID, "hola", _), Id, [])
            ),
            Ids),
    maplist(hilo_ok, Ids),
    findall(Fase, persistencia:estado(UserID, Fase, _, _), Fases),
    Fases == [buscar_tramite],
    !.

% ——————————————————————————————————————
% Historial acotado
% ——————————————————————————————————————

test(historial_acotado_por_env,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    setenv('CHITA_HIST_MAX', '5'),
    forall(between(1, 12, _), test_support:turno("hola", _)),
    test_support:usuario_test(UserID),
    test_support:historial_de(UserID, Historia),
    length(Historia, 5),
    append(_, [Ultimo], Historia),
    Ultimo = assistant-_,
    !.

test(historial_default_20,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    forall(between(1, 15, _), test_support:turno("hola", _)),
    test_support:usuario_test(UserID),
    test_support:historial_de(UserID, Historia),
    length(Historia, 20),
    !.

% ——————————————————————————————————————
% Exportacion tolerante
% ——————————————————————————————————————

test(exportacion_fallida_conserva_datos,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    iniciar_licencia_concurrencia,
    assertz(test_support:exportacion_fallida),
    test_support:turno("20123456789", _),
    test_support:turno("5/11/1990", R),
    sub_string(R, _, _, _, "No pudimos enviar"),
    test_support:usuario_test(UserID),
    once(persistencia:tramite_en_espera(UserID, 101, _, Ctx)),
    Ctx.export_fallido == true,
    test_support:exportaciones([]),
    findall(Clave, persistencia:dato_tramite(UserID, 101, _, Clave, _), Claves),
    msort(Claves, ['1', '2']),
    !.

test(restaurar_no_crea_estado_si_hay_espera,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    test_support:usuario_test(UserID),
    iniciar_espera(UserID, 'tid'),
    chatbot:restaurar_estado_si_falta(UserID, ejecutar_tramite, _{historia:[]}, []),
    \+ persistencia:estado(UserID, _, _, _),
    !.

% ——————————————————————————————————————
% Validadores
% ——————————————————————————————————————

test(validar_mensaje_dict_ok) :-
    chatbot:validar_mensaje_dict(_{message:_{user_id:"u1", text:"hola"}}, U, T),
    U == "u1",
    T == "hola",
    !.

test(validar_mensaje_dict_sin_text, [fail]) :-
    chatbot:validar_mensaje_dict(_{message:_{user_id:"u1"}}, _, _).

test(validar_mensaje_dict_texto_no_string, [fail]) :-
    chatbot:validar_mensaje_dict(_{message:_{user_id:"u1", text:42}}, _, _).

test(texto_http_acepta_string_y_atom) :-
    chatbot:texto_http("hola", "hola"),
    chatbot:texto_http(hola, "hola"),
    \+ chatbot:texto_http(42, _),
    !.

test(boolean_http_acepta_json) :-
    chatbot:boolean_http(true, true),
    chatbot:boolean_http(false, false),
    chatbot:boolean_http("true", true),
    chatbot:boolean_http("false", false),
    \+ chatbot:boolean_http("quizas", _),
    !.

test(a_entero_convierte_json) :-
    chatbot:a_entero(5, 5),
    chatbot:a_entero("7", 7),
    \+ chatbot:a_entero("x", _),
    !.

test(campo_texto_default) :-
    Dict = _{presente:"valor", nulo:null},
    chatbot:campo_texto(Dict, presente, "valor"),
    chatbot:campo_texto(Dict, ausente, ""),
    chatbot:campo_texto(Dict, nulo, ""),
    !.

% ——————————————————————————————————————
% Notificaciones asincronicas (sin HTTP)
% ——————————————————————————————————————

test(notificacion_accion1_encola_pendiente,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    test_support:turno("hola", _),
    test_support:usuario_test(UserID),
    iniciar_espera(UserID, 'tid'),
    variable_dni(Variable),
    mensaje_accion1([Variable], Mensaje),
    chatbot:procesar_notificacion(UserID, 'tid', Mensaje, Resultado),
    Resultado = en_pausa(_),
    once(persistencia:tramite_pendiente(UserID, 'tid', CtxPend, Pasos)),
    CtxPend.tramiteid == 'tid',
    Pasos = [paso('1', _, "DNI", "numero", [])],
    \+ persistencia:tramite_en_espera(UserID, _, 'tid', _),
    !.

test(notificacion_accion1_sin_estado_ejecuta,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    test_support:usuario_test(UserID),
    iniciar_espera(UserID, 'tid'),
    variable_dni(Variable),
    mensaje_accion1([Variable], Mensaje),
    chatbot:procesar_notificacion(UserID, 'tid', Mensaje, Resultado),
    Resultado = enviar(_Contexto, Texto, "completed", null),
    sub_string(Texto, _, _, _, "DNI"),
    once(persistencia:estado(UserID, ejecutar_tramite, _, [paso('1', _, _, _, _)])),
    \+ persistencia:tramite_en_espera(UserID, _, 'tid', _),
    !.

test(notificacion_accion2_arma_link,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    test_support:usuario_test(UserID),
    iniciar_espera(UserID, 'tid'),
    mensaje_accion2("https://ejemplo.test/x", Mensaje),
    chatbot:procesar_notificacion(UserID, 'tid', Mensaje, Resultado),
    Resultado = enviar(_, Texto, "completed", null),
    sub_string(Texto, _, _, _, "https://ejemplo.test/x"),
    \+ persistencia:tramite_en_espera(UserID, _, 'tid', _),
    !.

test(notificacion_accion4_arma_artifact,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    test_support:usuario_test(UserID),
    iniciar_espera(UserID, 'tid'),
    Variables = [_{'Mensaje':"Listo", 'Nombre':"comprobante",
                   'Contenido':"https://ejemplo.test/a.pdf"}],
    mensaje_accion4(Variables, Mensaje),
    chatbot:procesar_notificacion(UserID, 'tid', Mensaje, Resultado),
    Resultado = enviar(_, Texto, "completed", Artifacto),
    sub_string(Texto, _, _, _, "Listo"),
    Artifacto.parts = [Parte],
    Parte.kind == "file",
    Parte.file.uri == "https://ejemplo.test/a.pdf",
    Parte.file.mimeType == "application/pdf",
    \+ persistencia:tramite_en_espera(UserID, _, 'tid', _),
    !.

test(notificacion_accion4_variable_sin_nombre,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    test_support:usuario_test(UserID),
    iniciar_espera(UserID, 'tid'),
    Variables = [_{'Mensaje':"Listo", 'Contenido':"https://ejemplo.test/a.pdf"}],
    mensaje_accion4(Variables, Mensaje),
    chatbot:procesar_notificacion(UserID, 'tid', Mensaje, Resultado),
    Resultado = enviar(_, _, "completed", Artifacto),
    Artifacto.parts = [Parte],
    Parte.kind == "file",
    Parte.name == "resultado",
    Parte.file.uri == "https://ejemplo.test/a.pdf",
    !.

test(notificacion_accion4_payload_incompleto,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    test_support:usuario_test(UserID),
    iniciar_espera(UserID, 'tid'),
    Variables = [no_es_dict, _{'Mensaje':"Listo"}],
    mensaje_accion4(Variables, Mensaje),
    chatbot:procesar_notificacion(UserID, 'tid', Mensaje, Resultado),
    Resultado = enviar(_, Texto, "completed", null),
    sub_string(Texto, _, _, _, "Listo"),
    !.

test(notificacion_accion4_variables_no_lista,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    test_support:usuario_test(UserID),
    iniciar_espera(UserID, 'tid'),
    Variables = "no es lista",
    mensaje_accion4(Variables, Mensaje),
    chatbot:procesar_notificacion(UserID, 'tid', Mensaje, Resultado),
    Resultado = enviar(_, Texto, "completed", null),
    sub_string(Texto, _, _, _, "incompleta"),
    !.

test(notificacion_accion_desconocida_conserva_espera,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    test_support:usuario_test(UserID),
    iniciar_espera(UserID, 'tid'),
    chatbot:procesar_notificacion(UserID, 'tid', _{'Accion':9}, Resultado),
    Resultado == accion_desconocida(9),
    persistencia:tramite_en_espera(UserID, 101, 'tid', _),
    !.

test(notificacion_accion_invalida_conserva_espera,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    test_support:usuario_test(UserID),
    iniciar_espera(UserID, 'tid'),
    chatbot:procesar_notificacion(UserID, 'tid', _{'Otro':1}, Resultado),
    Resultado == accion_invalida,
    persistencia:tramite_en_espera(UserID, 101, 'tid', _),
    !.

test(notificacion_tramite_inexistente,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    test_support:usuario_test(UserID),
    mensaje_accion2("https://ejemplo.test/x", Mensaje),
    chatbot:procesar_notificacion(UserID, 'nope', Mensaje, Resultado),
    Resultado == sin_tramite,
    !.

:- end_tests(concurrencia).
