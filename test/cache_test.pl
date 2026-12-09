:- use_module(library(plunit)).
:- use_module('test_support.pl').

/** <module> Tests de la cache de preguntas (fase 2.1).

Cubren tolerancia a archivos corruptos, versionado de entradas y la escritura
atomica (tmp + rename).  Tambien fijan el saneamiento de preguntas generadas
por el LLM.
*/

escribir_archivo(Archivo, Texto) :-
    setup_call_cleanup(
        open(Archivo, write, S, [encoding(utf8)]),
        write(S, Texto),
        close(S)
    ).

leer_terminos(Archivo, Terminos) :-
    setup_call_cleanup(
        open(Archivo, read, S, [encoding(utf8)]),
        leer_terminos_stream(S, Terminos),
        close(S)
    ).

leer_terminos_stream(S, [T|Ts]) :-
    read(S, T),
    T \== end_of_file,
    !,
    leer_terminos_stream(S, Ts).
leer_terminos_stream(_, []).

:- begin_tests(cache).

test(archivo_corrupto_no_impide_cargar,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    test_support:cache_path(Cache),
    escribir_archivo(Cache, "esto no es prolog (((.\n"),
    chatbot:cargar_preguntas_cache,
    findall(V-T-C-P, chatbot:pregunta_cache(V, T, C, P), []),
    !.

test(version_vieja_se_ignora,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    test_support:cache_path(Cache),
    escribir_archivo(Cache,
        "pregunta_cache(1, 101, '1', \"vieja\").\npregunta_cache(2, 101, '2', \"nueva\").\n"),
    chatbot:cargar_preguntas_cache,
    findall(V-P, chatbot:pregunta_cache(V, 101, '2', P), [2-"nueva"]),
    \+ chatbot:pregunta_cache(1, _, _, _),
    !.

test(guardar_escribe_tmp_y_renombra,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    test_support:cache_path(Cache),
    chatbot:assertz(pregunta_cache(2, 101, '1', "¿Cuál es tu DNI?")),
    chatbot:assertz(pregunta_cache(2, 102, '2', "¿Sos mayor?")),
    chatbot:guardar_preguntas_cache,
    atom_concat(Cache, '.tmp', Tmp),
    \+ exists_file(Tmp),
    leer_terminos(Cache, Terminos),
    Terminos = [pregunta_cache(2, 101, '1', "¿Cuál es tu DNI?"),
                pregunta_cache(2, 102, '2', "¿Sos mayor?")],
    !.

test(guardar_reemplaza_contenido_previo,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    test_support:cache_path(Cache),
    chatbot:assertz(pregunta_cache(2, 101, '1', "pregunta vieja")),
    chatbot:guardar_preguntas_cache,
    retractall(chatbot:pregunta_cache(_, _, _, _)),
    chatbot:assertz(pregunta_cache(2, 102, '2', "pregunta nueva")),
    chatbot:guardar_preguntas_cache,
    leer_terminos(Cache, [pregunta_cache(2, 102, '2', "pregunta nueva")]),
    !.

test(sanitizar_quita_prefijo_y_markdown) :-
    chatbot:sanitizar_pregunta("Pregunta: **¿Cuál es tu DNI?**", Pregunta),
    Pregunta == "¿Cuál es tu DNI?",
    !.

test(sanitizar_quita_fence) :-
    chatbot:sanitizar_pregunta("```\n¿Cuál es tu DNI?\n```", Pregunta),
    Pregunta == "¿Cuál es tu DNI?",
    !.

test(sanitizar_rechaza_fence_embebido) :-
    \+ chatbot:sanitizar_pregunta("¿Cuál es ```tu``` DNI?", _).

test(sanitizar_rechaza_preambulo) :-
    \+ chatbot:sanitizar_pregunta(
           "¡Claro! Aquí tienes la pregunta: ¿Cuál es tu DNI?", _).

test(sanitizar_acepta_pregunta_plana) :-
    chatbot:sanitizar_pregunta("  ¿Cuál es tu DNI?  ", Pregunta),
    Pregunta == "¿Cuál es tu DNI?",
    !.

test(sanitizar_rechaza_texto_vacio) :-
    \+ chatbot:sanitizar_pregunta("   ", _).

:- end_tests(cache).
