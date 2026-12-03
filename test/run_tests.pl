:- use_module(library(plunit)).
:- use_module(library(apply), [maplist/2]).

/** <module> Entrypoint de la suite de tests de Chita.

Uso (desde la raiz del repo):
    swipl -q -f none test/run_tests.pl            % toda la suite
    swipl -q -f none test/run_tests.pl harness    % solo una unidad

Normalmente se invoca con ./chita.sh test [unidad].

Carga todos los archivos de test con sufijo _test.pl y devuelve exit code 0
si todo pasa, 1 si alguna unidad falla o si un archivo no compila.
*/

:- dynamic test_dir/1.

:- retractall(test_dir(_)),
   prolog_load_context(directory, Directorio),
   assertz(test_dir(Directorio)).

:- initialization(main, main).

main :-
    (   catch(cargar_tests, ErrorCarga,
              (   print_message(error, ErrorCarga),
                  halt(1)
              ))
    ->  true
    ;   halt(1)
    ),
    (   current_prolog_flag(argv, [Unidad|_]),
        Unidad \== ""
    ->  atom_string(UnidadAtom, Unidad),
        Correr = run_tests(UnidadAtom)
    ;   Correr = run_tests
    ),
    (   catch(Correr, Error,
              (   print_message(error, Error),
                  fail
              ))
    ->  halt(0)
    ;   halt(1)
    ).

cargar_tests :-
    test_dir(Directorio),
    atomic_list_concat([Directorio, '/*_test.pl'], Patron),
    expand_file_name(Patron, Archivos),
    Archivos \== [],
    maplist(cargar_test, Archivos).

cargar_test(Archivo) :-
    load_files(Archivo, [syntax_errors(error)]).
