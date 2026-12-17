:- use_module(library(plunit)).
:- use_module('test_support.pl').

/** <module> Golden conversations (fase 2.5).

Conversaciones curadas y anonimizadas: los flujos se reescribieron a partir
de trazas reales de logs/prolog.log (sin copiar datos personales) y se
montaron sobre el catalogo de fixtures.pl.  No se hace replay de logs.

Las assertions son por fase, estado persistido, exportacion y substrings
estables; nunca por el texto exacto del LLM.  La unica igualdad textual es la
despedida canonica.

Cada flujo determinista corre dos veces, en rules y en hybrid: en rules no hay
LLM disponible; en hybrid las reglas deben resolver todo sin consultarlo.
El fallback de texto libre con shortlist se prueba en hybrid con una
respuesta mockeada y su variante rules sin LLM.

setup_harness/0 fija CHITA_NLU_MODE=rules; los casos hybrid lo cambian
despues con golden_fijar_modo/1.

Los helpers llevan prefijo golden_ porque todos los archivos de test se cargan
en el mismo modulo user.
*/

% ——————————————————————————————————————
% Helpers
% ——————————————————————————————————————

golden_fijar_modo(Modo) :-
    setenv('CHITA_NLU_MODE', Modo).

golden_turno_dice(Texto, Sub) :-
    test_support:turno(Texto, Respuesta),
    (   sub_string(Respuesta, _, _, _, Sub)
    ->  true
    ;   format(user_error,
               "Golden: la respuesta a «~w» no contiene «~w»: ~s~n",
               [Texto, Sub, Respuesta]),
        fail
    ).

golden_sin_llm :-
    test_support:mock_llm_llamadas([]).

golden_una_llamada(Llamada) :-
    test_support:mock_llm_llamadas([Llamada]).

golden_datos_tramite(UserID, Tramite, Datos) :-
    findall(Clave-Valor,
            persistencia:dato_tramite(UserID, Tramite, _, Clave, Valor),
            Datos0),
    msort(Datos0, Datos).

golden_sin_pendiente(UserID) :-
    \+ persistencia:tramite_pendiente(UserID, _, _, _).

golden_iniciar_licencia :-
    golden_turno_dice("quiero la licencia de conducir", "licencia de conducir"),
    test_support:fase_actual(confirmar_tramite),
    golden_turno_dice("sí", "Instrucciones"),
    test_support:fase_actual(elegir_modo_tramite),
    golden_turno_dice("sí", "DNI"),
    test_support:fase_actual(ejecutar_tramite).

% ——————————————————————————————————————
% Flujos por caso
% ——————————————————————————————————————

golden_licencia_ok(Modo) :-
    golden_fijar_modo(Modo),
    golden_iniciar_licencia,
    golden_turno_dice("20123456789", "fecha de nacimiento"),
    golden_turno_dice("05/11/1990", "se está procesando"),
    test_support:fase_actual(none),
    test_support:usuario_test(UserID),
    golden_datos_tramite(UserID, 101, ['1'-"20123456789", '2'-"5/11/1990"]),
    test_support:exportaciones([exportacion(UserID, 101, _, _, _)]),
    once(persistencia:tramite_en_espera(UserID, 101, _, _)),
    golden_sin_llm.

golden_libre_deuda_varias_opciones(Modo) :-
    golden_fijar_modo(Modo),
    test_support:turno("libre deuda", R1),
    sub_string(R1, _, _, _, "Encontré varias opciones:"),
    sub_string(R1, _, _, _, "Libre deuda municipio de escobar"),
    sub_string(R1, _, _, _, "Pilar"),
    test_support:fase_actual(buscar_tramite),
    % Se elige por nombre, sin depender del orden en que se listaron.
    golden_turno_dice("libre deuda municipio de pilar", "¿Querés iniciarlo?"),
    test_support:fase_actual(confirmar_tramite),
    test_support:usuario_test(UserID),
    once(persistencia:estado(UserID, confirmar_tramite, Contexto, _)),
    Contexto.tramite == 104,
    test_support:turno("sí", R3),
    sub_string(R3, _, _, _, "Instrucciones"),
    sub_string(R3, _, _, _, "libre deuda municipio de pilar"),
    test_support:fase_actual(none),
    golden_sin_pendiente(UserID),
    test_support:exportaciones([]),
    golden_sin_llm.

golden_cancelacion(Modo) :-
    golden_fijar_modo(Modo),
    golden_iniciar_licencia,
    golden_turno_dice("cancelar", "cancelamos"),
    test_support:fase_actual(none),
    test_support:usuario_test(UserID),
    golden_sin_pendiente(UserID),
    test_support:exportaciones([]),
    golden_sin_llm.

golden_pausa_despedida_reanudacion(Modo) :-
    golden_fijar_modo(Modo),
    golden_iniciar_licencia,
    golden_turno_dice("pausar", "pausa"),
    test_support:fase_actual(none),
    test_support:usuario_test(UserID),
    once(persistencia:tramite_pendiente(UserID, _, Contexto1, Pasos1)),
    Contexto1.tramite == 101,
    length(Pasos1, 2),
    test_support:turno("chau", RChau),
    RChau == "Gracias por usar el asistente. ¡Hasta luego!",
    test_support:fase_actual(none),
    once(persistencia:tramite_pendiente(UserID, _, Contexto2, Pasos2)),
    Contexto2.tramite == 101,
    length(Pasos2, 2),
    golden_turno_dice("continuar", "pendiente"),
    test_support:fase_actual(confirmar_continuar_tramite),
    golden_sin_pendiente(UserID),
    golden_turno_dice("sí", "DNI"),
    test_support:fase_actual(ejecutar_tramite),
    golden_sin_llm.

golden_ambiguedad_sin_llm(Modo) :-
    golden_fijar_modo(Modo),
    golden_turno_dice("no sé", "No te entendí"),
    test_support:fase_actual(buscar_tramite),
    golden_sin_llm.

golden_turno_medico(Modo) :-
    golden_fijar_modo(Modo),
    golden_turno_dice("turno medico", "turno medico"),
    test_support:fase_actual(confirmar_tramite),
    golden_turno_dice("sí", "Instrucciones"),
    test_support:fase_actual(elegir_modo_tramite),
    golden_turno_dice("sí", "mayor de edad"),
    test_support:fase_actual(ejecutar_tramite),
    golden_turno_dice("sí", "tipo de turno"),
    golden_turno_dice("2", "se está procesando"),
    test_support:fase_actual(none),
    test_support:usuario_test(UserID),
    golden_datos_tramite(UserID, 102, ['1'-"si", '2'-"E"]),
    test_support:exportaciones([exportacion(UserID, 102, _, _, _)]),
    once(persistencia:tramite_en_espera(UserID, 102, _, _)),
    golden_sin_llm.

% ——————————————————————————————————————
% Tests PLUnit
% ——————————————————————————————————————

:- begin_tests(golden).

% 1. Licencia OK
test(licencia_ok_rules,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    golden_licencia_ok(rules),
    !.

test(licencia_ok_hybrid,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    golden_licencia_ok(hybrid),
    !.

% 2. Libre deuda con varias opciones
test(libre_deuda_varias_opciones_rules,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    golden_libre_deuda_varias_opciones(rules),
    !.

test(libre_deuda_varias_opciones_hybrid,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    golden_libre_deuda_varias_opciones(hybrid),
    !.

% 3. Cancelacion
test(cancelacion_rules,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    golden_cancelacion(rules),
    !.

test(cancelacion_hybrid,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    golden_cancelacion(hybrid),
    !.

% 4. Pausa + despedida + reanudacion
test(pausa_despedida_reanudacion_rules,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    golden_pausa_despedida_reanudacion(rules),
    !.

test(pausa_despedida_reanudacion_hybrid,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    golden_pausa_despedida_reanudacion(hybrid),
    !.

% 5. Ambiguedad sin LLM
test(ambiguedad_sin_llm_rules,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    golden_ambiguedad_sin_llm(rules),
    !.

test(ambiguedad_sin_llm_hybrid,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    golden_ambiguedad_sin_llm(hybrid),
    !.

% 6. Texto libre con shortlist
test(texto_libre_shortlist_hybrid,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    golden_fijar_modo(hybrid),
    test_support:mock_llm_encolar(
        json(_{accion:"iniciar_nuevo",
               tramite_id:null,
               tramite_nuevo:"101",
               respuesta:"¿Querés iniciar la licencia de conducir?"})),
    golden_turno_dice("tengo el carnet de conducir vencido",
                      "licencia de conducir"),
    test_support:fase_actual(confirmar_tramite),
    test_support:usuario_test(UserID),
    once(persistencia:estado(UserID, confirmar_tramite, Contexto, _)),
    Contexto.tramite == 101,
    golden_una_llamada(llamada(mock, Request)),
    get_dict(messages, Request, [Sistema|_]),
    get_dict(role, Sistema, "system"),
    get_dict(content, Sistema, Prompt),
    sub_string(Prompt, _, _, _, "licencia de conducir"),
    !.

test(texto_libre_sin_llm_rules,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    golden_fijar_modo(rules),
    golden_turno_dice("tengo el carnet de conducir vencido",
                      "No encontré ese trámite"),
    test_support:fase_actual(buscar_tramite),
    golden_sin_llm,
    !.

% 7. Turno medico con opciones
test(turno_medico_opciones_rules,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    golden_turno_medico(rules),
    !.

test(turno_medico_opciones_hybrid,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    golden_turno_medico(hybrid),
    !.

:- end_tests(golden).
