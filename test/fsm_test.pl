:- use_module(library(plunit)).
:- use_module('test_support.pl').

/** <module> Tests de la maquina de estados del dialogo (fase 2.1).

Cubren el flujo completo, pausa/continuacion, cancelacion, despedida con
pendiente, opciones guardadas como valor, mapeo A2A e invariantes de estado.
*/

iniciar_licencia :-
    test_support:turno("quiero la licencia de conducir", _),
    test_support:turno("sí", _),
    test_support:turno("sí", _).

iniciar_turno_medico :-
    test_support:turno("turno medico", _),
    test_support:turno("sí", _),
    test_support:turno("sí", _).

:- begin_tests(fsm).

% ——————————————————————————————————————
% Flujo completo
% ——————————————————————————————————————

test(flujo_completo_con_opciones,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    test_support:turno("turno medico", R1),
    sub_string(R1, _, _, _, "turno medico"),
    test_support:turno("sí", R2),
    sub_string(R2, _, _, _, "información"),
    test_support:turno("sí", R3),
    sub_string(R3, _, _, _, "mayor de edad"),
    test_support:turno("sí", R4),
    sub_string(R4, _, _, _, "tipo de turno"),
    test_support:turno("2", R5),
    sub_string(R5, _, _, _, "se está procesando"),
    test_support:fase_actual(none),
    test_support:usuario_test(UserID),
    findall(Clave-Valor,
            persistencia:dato_tramite(UserID, 102, _, Clave, Valor),
            Datos),
    msort(Datos, ['1'-"si", '2'-"E"]),
    test_support:exportaciones([exportacion(UserID, 102, _, _, _)]),
    !.

test(opcion_por_etiqueta_guarda_valor,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    iniciar_turno_medico,
    test_support:turno("sí", _),
    test_support:turno("General", _),
    test_support:usuario_test(UserID),
    once(persistencia:dato_tramite(UserID, 102, _, '2', Valor)),
    Valor == "G",
    !.

test(confirmar_no_vuelve_a_buscar,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    test_support:turno("quiero la licencia de conducir", _),
    test_support:turno("no", R),
    sub_string(R, _, _, _, "contame entonces"),
    test_support:fase_actual(buscar_tramite),
    !.

test(confirmar_reintenta_si_no_entiende,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    test_support:turno("quiero la licencia de conducir", _),
    test_support:turno("no sé", R1),
    sub_string(R1, _, _, _, "responder sí o no"),
    test_support:fase_actual(confirmar_tramite),
    test_support:turno("sí", R2),
    sub_string(R2, _, _, _, "información"),
    test_support:fase_actual(elegir_modo_tramite),
    !.

test(flujo_no_automatizado_informa_sin_estado,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    test_support:turno("libre deuda escobar", R1),
    sub_string(R1, _, _, _, "libre deuda"),
    test_support:turno("sí", R2),
    sub_string(R2, _, _, _, "Instrucciones"),
    test_support:fase_actual(none),
    !.

% ——————————————————————————————————————
% Pausa, continuacion y cancelacion
% ——————————————————————————————————————

test(pausa_guarda_pendiente,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    iniciar_licencia,
    test_support:turno("pausar", R),
    sub_string(R, _, _, _, "pausa"),
    test_support:fase_actual(none),
    test_support:usuario_test(UserID),
    once(persistencia:tramite_pendiente(UserID, _, Contexto, Pasos)),
    Contexto.tramite == 101,
    length(Pasos, 2),
    !.

test(continuar_retoma_el_paso,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    iniciar_licencia,
    test_support:turno("pausar", _),
    test_support:turno("continuar", R1),
    sub_string(R1, _, _, _, "pendiente"),
    test_support:fase_actual(confirmar_continuar_tramite),
    test_support:turno("sí", R2),
    sub_string(R2, _, _, _, "DNI"),
    test_support:fase_actual(ejecutar_tramite),
    test_support:turno("20123456789", R3),
    sub_string(R3, _, _, _, "fecha de nacimiento"),
    test_support:turno("05/11/1990", R4),
    sub_string(R4, _, _, _, "se está procesando"),
    test_support:fase_actual(none),
    !.

test(confirmar_continuar_no_conserva_pendiente,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    iniciar_licencia,
    test_support:turno("pausar", _),
    test_support:turno("continuar", _),
    test_support:fase_actual(confirmar_continuar_tramite),
    test_support:turno("no", R),
    sub_string(R, _, _, _, "contame entonces"),
    test_support:fase_actual(buscar_tramite),
    test_support:usuario_test(UserID),
    once(persistencia:tramite_pendiente(UserID, _, _, Pasos)),
    length(Pasos, 2),
    !.

test(cancelar_descarta_el_tramite,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    iniciar_licencia,
    test_support:turno("cancelar", R),
    sub_string(R, _, _, _, "cancelamos"),
    test_support:fase_actual(none),
    test_support:usuario_test(UserID),
    \+ persistencia:tramite_pendiente(UserID, _, _, _),
    !.

test(despedida_guarda_pendiente,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    iniciar_licencia,
    test_support:turno("20123456789", _),
    test_support:turno("chau", R),
    R == "Gracias por usar el asistente. ¡Hasta luego!",
    test_support:fase_actual(none),
    test_support:usuario_test(UserID),
    once(persistencia:tramite_pendiente(UserID, _, _, Pasos)),
    Pasos = [paso('2', _, _, _, _)],
    !.

% ——————————————————————————————————————
% Estados A2A
% ——————————————————————————————————————

test(estado_a2a_fases_piden_input,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    chatbot:estado_a2a(buscar_tramite, _{}, "input-required", null),
    chatbot:estado_a2a(confirmar_tramite, _{}, "input-required", null),
    chatbot:estado_a2a(elegir_modo_tramite, _{}, "input-required", null),
    chatbot:estado_a2a(ejecutar_tramite, _{}, "input-required", null),
    chatbot:estado_a2a(confirmar_continuar_tramite, _{}, "input-required", null),
    !.

test(estado_respuesta_despedida_es_canceled,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    chatbot:estado_respuesta_a2a(
        "usuario_test",
        "Gracias por usar el asistente. ¡Hasta luego!",
        _{canal:a2a}, "canceled", null),
    !.

test(estado_respuesta_trabajando,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    Ctx = _{canal:a2a, tramite:101, tramiteid:'tid', historia:[]},
    persistencia:assert_tramite_en_espera("usuario_test", 101, 'tid', Ctx),
    chatbot:estado_respuesta_a2a(
        "usuario_test",
        "Tu trámite se está procesando, te avisaremos cuando esté listo.",
        Ctx, "working", null),
    !.

test(estado_respuesta_auth_con_qr,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    CtxEspera = _{canal:a2a, tramite:101, tramiteid:'tid',
                  auth_required:true,
                  deep_link_verificacion:"openid4vp://abc"},
    persistencia:assert_tramite_en_espera("usuario_test", 101, 'tid', CtxEspera),
    chatbot:estado_respuesta_a2a(
        "usuario_test", "Por favor identifícate para continuar.",
        _{canal:a2a}, "auth-required", Artifact),
    Artifact.name == "identificacion-qr",
    Artifact.parts = [_, _{kind:"file", file:File}],
    File.uri == "openid4vp://abc",
    !.

test(estado_respuesta_auth_sin_qr,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    CtxEspera = _{canal:a2a, tramite:101, tramiteid:'tid',
                  auth_required:true},
    persistencia:assert_tramite_en_espera("usuario_test", 101, 'tid', CtxEspera),
    chatbot:estado_respuesta_a2a(
        "usuario_test", "No pude iniciar la verificación de identidad.",
        _{canal:a2a}, "auth-required", null),
    !.

test(despedida_es_mensaje_canonico,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    test_support:turno("chau", R),
    R == "Gracias por usar el asistente. ¡Hasta luego!",
    chatbot:es_mensaje_despedida(R),
    !.

% ——————————————————————————————————————
% Invariantes
% ——————————————————————————————————————

test(un_solo_estado_por_usuario,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    test_support:turno("hola", _),
    test_support:turno("quiero la licencia de conducir", _),
    test_support:turno("sí", _),
    test_support:turno("sí", _),
    test_support:usuario_test(UserID),
    findall(Fase, persistencia:estado(UserID, Fase, _, _), Fases),
    Fases = [ejecutar_tramite],
    !.

test(error_de_catalogo_conserva_estado,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    iniciar_licencia,
    test_support:usuario_test(UserID),
    once(persistencia:estado(UserID, ejecutar_tramite, CtxAntes, PasosAntes)),
    retractall(tramite_json:tramite_codigo_nombre_descripcion_motor(101, _, _, _)),
    test_support:turno_crudo("20123456789", R),
    sub_string(R, _, _, _, "problema interno"),
    test_support:fase_actual(ejecutar_tramite),
    once(persistencia:estado(UserID, ejecutar_tramite, CtxDespues, PasosDespues)),
    CtxDespues =@= CtxAntes,
    PasosDespues == PasosAntes,
    !.

:- end_tests(fsm).
