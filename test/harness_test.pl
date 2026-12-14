:- use_module(library(plunit)).
:- use_module(library(json)).
:- use_module('test_support.pl').

/** <module> Smoke tests del harness (fase 2.0).

No prueban la logica de negocio: prueban que el banco de pruebas aisla DB,
cache, catalogo, LLM y Kafka.  Los tests de gramatica, NLU y FSM llegan en 2.1.
*/

:- begin_tests(harness).

test(db_y_cache_temporales,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    test_support:db_path(Db),
    test_support:cache_path(Cache),
    Db \== 'chatbot.db',
    Cache \== 'pregunta_cache.pl',
    sub_atom(Db, _, _, _, "chita-test-"),
    sub_atom(Cache, _, _, _, "chita-test-"),
    persistencia:assert_estado("u1", buscar_tramite, _{historia: []}, []),
    once(persistencia:estado("u1", buscar_tramite, _, _)),
    !.

test(cache_temporal_escritura,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    test_support:cache_path(Cache),
    test_support:codigo_fixture(lic, Lic),
    chatbot:assertz(pregunta_cache(2, Lic, '1', "¿Cuál es tu DNI?")),
    chatbot:guardar_preguntas_cache,
    exists_file(Cache),
    atom_concat(Cache, '.tmp', Tmp),
    \+ exists_file(Tmp),
    setup_call_cleanup(
        open(Cache, read, S, [encoding(utf8)]),
        read(S, Termino),
        close(S)
    ),
    Termino = pregunta_cache(2, Lic, '1', _),
    !.

test(conversacion_confirmacion,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    test_support:turno("hola", R1),
    sub_string(R1, _, _, _, "Hola"),
    test_support:fase_actual(buscar_tramite),
    test_support:turno("quiero sacar la licencia de conducir", R2),
    sub_string(R2, _, _, _, "licencia de conducir"),
    test_support:fase_actual(confirmar_tramite),
    test_support:turno("sí", R3),
    sub_string(R3, _, _, _, "información"),
    test_support:fase_actual(elegir_modo_tramite),
    !.

test(sin_match_en_rules_no_llama,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    test_support:turno("quiero anotar a mi hijo en la escuela", Respuesta),
    sub_string(Respuesta, _, _, _, "No encontré"),
    test_support:mock_llm_llamadas([]),
    test_support:fase_actual(buscar_tramite),
    !.

test(flujo_completo_con_exportacion,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    test_support:codigo_fixture(lic, Lic),
    test_support:turno("hola", R1),
    sub_string(R1, _, _, _, "Hola"),
    test_support:turno("quiero sacar la licencia de conducir", R2),
    sub_string(R2, _, _, _, "licencia de conducir"),
    test_support:turno("sí", R3),
    sub_string(R3, _, _, _, "información"),
    test_support:turno("sí", R4),
    sub_string(R4, _, _, _, "DNI"),
    test_support:turno("20123456789", R5),
    sub_string(R5, _, _, _, "fecha de nacimiento"),
    test_support:turno("05/11/1990", R6),
    sub_string(R6, _, _, _, "se está procesando"),
    test_support:fase_actual(none),
    once(persistencia:tramite_en_espera("usuario_test", Lic, TramiteID, _)),
    atom(TramiteID),
    test_support:exportaciones([Exportacion]),
    Exportacion = exportacion("usuario_test", Lic, TramiteID, "", Contexto),
    Contexto.tramite == Lic,
    Contexto.accion == 3,
    test_support:cache_path(Cache),
    exists_file(Cache),
    !.

test(exportacion_interceptada,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    Contexto = _{canal: whatsapp},
    test_support:codigo_fixture(lic, Lic),
    chatbot:exportar_tramite("u1", Lic, "tid-1", "", Contexto),
    test_support:exportaciones([Exportacion]),
    Exportacion = exportacion("u1", Lic, "tid-1", "", Contexto),
    !.

test(llm_mock_texto,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    test_support:mock_llm_encolar(texto("respuesta mock")),
    chatbot:call_llm_with_context([user-"hola"], Respuesta),
    Respuesta == "respuesta mock",
    test_support:mock_llm_llamadas([llamada(mock, _)]),
    !.

test(llm_mock_reintenta_500,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    setenv('CHITA_LLM_RETRIES', '1'),
    test_support:mock_llm_encolar(http(500, texto("fallo transitorio"))),
    test_support:mock_llm_encolar(texto("respuesta tras retry")),
    chatbot:call_llm_with_context([user-"hola"], Respuesta),
    Respuesta == "respuesta tras retry",
    test_support:mock_llm_llamadas([llamada(mock, _), llamada(mock, _)]),
    !.

test(llm_mock_json,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    test_support:mock_llm_encolar(json(_{intent: "confirmar_si"})),
    chatbot:call_llm_json([user-"sí"], Respuesta),
    atom_json_dict(Respuesta, Dict, []),
    Dict.intent == "confirmar_si",
    !.

:- end_tests(harness).
