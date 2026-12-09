:- use_module(library(plunit)).
:- use_module('../nlu.pl').
:- use_module('test_support.pl').

/** <module> Tests de regresion de nlu.pl (fase 2.1).

Cubren actos de dialogo, busqueda de tramites en el catalogo (typos, alias y
truncamientos), shortlist para el fallback del LLM, seleccion sobre una lista
ya mostrada y las variables de entorno que eligen el modo NLU.
*/

catalogo_fixture([
    _{codigo:101, nombre:"licencia de conducir",
      entidad:"Escobar", categoria:"licencia"},
    _{codigo:102, nombre:"turno medico",
      entidad:"Escobar", categoria:"turno"},
    _{codigo:103, nombre:"libre deuda municipio de escobar",
      entidad:"Escobar", categoria:"libre_deuda"},
    _{codigo:104, nombre:"libre deuda municipio de pilar",
      entidad:"Pilar", categoria:"libre_deuda"},
    _{codigo:105, nombre:"certificado de nacimiento",
      entidad:"", categoria:"certificado"}
]).

candidatos_lista([
    _{codigo:101, nombre:"licencia de conducir"},
    _{codigo:102, nombre:"turno medico"}
]).

:- begin_tests(nlu).

% ——————————————————————————————————————
% Actos de dialogo
% ——————————————————————————————————————

test(acto_saludo) :-
    nlu:acto_dialogo("hola", saludo),
    nlu:acto_dialogo("buenas tardes", saludo),
    !.

test(acto_despedida) :-
    nlu:acto_dialogo("gracias", despedida),
    nlu:acto_dialogo("chau", despedida),
    !.

test(acto_ayuda) :-
    nlu:acto_dialogo("ayuda", ayuda),
    nlu:acto_dialogo("que podes hacer", ayuda),
    !.

test(acto_afirmacion) :-
    nlu:acto_dialogo("sí", afirmacion),
    nlu:acto_dialogo("dale", afirmacion),
    !.

test(acto_negacion) :-
    nlu:acto_dialogo("no", negacion),
    !.

test(acto_ambiguo) :-
    nlu:acto_dialogo("no sé", ambiguo),
    nlu:acto_dialogo("tal vez", ambiguo),
    !.

test(acto_pausa) :-
    nlu:acto_dialogo("pausar", pausa),
    nlu:acto_dialogo("más tarde", pausa),
    !.

test(acto_cancelacion) :-
    nlu:acto_dialogo("cancelar", cancelacion),
    nlu:acto_dialogo("dejalo", cancelacion),
    !.

test(acto_reanudacion) :-
    nlu:acto_dialogo("continuar", reanudacion),
    nlu:acto_dialogo("retomar", reanudacion),
    !.

test(acto_ninguno) :-
    nlu:acto_dialogo("necesito un turno", ninguno),
    nlu:acto_dialogo("turno", ninguno),
    nlu:acto_dialogo("gracias, quiero sacar turno", ninguno),
    nlu:acto_dialogo("quiero la licencia", ninguno),
    !.

test(si_no_directo) :-
    gramatica:si_no("si", si),
    gramatica:si_no("no", no),
    gramatica:si_no("no se", ambiguo),
    gramatica:si_no("xyz", ambiguo),
    !.

test(si_no_ambiguo_no_es_explicito) :-
    gramatica:si_no("xyz", ambiguo),
    \+ gramatica:es_ambiguo_explicito("xyz"),
    !.

test(control_tramite_directo) :-
    gramatica:control_tramite("pausar", pausar),
    gramatica:control_tramite("cancelar", cancelar),
    gramatica:control_tramite("continuar", continuar),
    gramatica:control_tramite("hola", ninguno),
    !.

% ——————————————————————————————————————
% Candidatos en el catalogo
% ——————————————————————————————————————

test(candidatos_unico) :-
    catalogo_fixture(Catalogo),
    nlu:candidatos_en_catalogo("licencia de conducir", Catalogo,
                               unico(Candidato)),
    Candidato.codigo == 101,
    !.

test(candidatos_varios) :-
    catalogo_fixture(Catalogo),
    nlu:candidatos_en_catalogo("libre deuda", Catalogo, varios(Candidatos)),
    findall(Codigo, ( member(C, Candidatos),
                      get_dict(codigo, C, Codigo) ), Codigos),
    msort(Codigos, [103, 104]),
    !.

test(candidatos_ninguno) :-
    catalogo_fixture(Catalogo),
    nlu:candidatos_en_catalogo("pasaporte", Catalogo, ninguno),
    !.

test(candidatos_typo) :-
    catalogo_fixture(Catalogo),
    nlu:candidatos_en_catalogo("licensia de conducir", Catalogo,
                               unico(Candidato)),
    Candidato.codigo == 101,
    Candidato.puntaje >= 90,
    !.

test(candidatos_alias) :-
    catalogo_fixture(Catalogo),
    nlu:candidatos_en_catalogo("quiero manejar", Catalogo, unico(Candidato)),
    Candidato.codigo == 101,
    !.

test(candidatos_truncamiento) :-
    catalogo_fixture(Catalogo),
    nlu:candidatos_en_catalogo("licen", Catalogo, unico(Candidato)),
    Candidato.codigo == 101,
    !.

test(candidatos_texto_vacio) :-
    catalogo_fixture(Catalogo),
    nlu:candidatos_en_catalogo("", Catalogo, ninguno),
    !.

test(candidatos_palabra_corta) :-
    catalogo_fixture(Catalogo),
    nlu:candidatos_en_catalogo("turno", Catalogo, unico(Candidato)),
    Candidato.codigo == 102,
    !.

% ——————————————————————————————————————
% Shortlist (catalogo vivo de los fixtures)
% ——————————————————————————————————————

test(shortlist_orden_y_limite,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    nlu:shortlist_tramites("libre deuda", 1, [Primero]),
    Primero.codigo == 103,
    nlu:shortlist_tramites("libre deuda", 8, Todos),
    length(Todos, 2),
    !.

test(shortlist_sin_match,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    nlu:shortlist_tramites("pasaporte", 8, []),
    !.

% ——————————————————————————————————————
% Seleccion sobre una lista ya mostrada
% ——————————————————————————————————————

test(resolver_por_indice) :-
    candidatos_lista(Candidatos),
    nlu:resolver_candidato_previo("2", Candidatos, ok(Elegido)),
    Elegido.codigo == 102,
    !.

test(resolver_por_palabra) :-
    candidatos_lista(Candidatos),
    nlu:resolver_candidato_previo("dos", Candidatos, ok(Elegido)),
    Elegido.codigo == 102,
    !.

test(resolver_por_indice_con_palabra) :-
    candidatos_lista(Candidatos),
    nlu:resolver_candidato_previo("opcion 2", Candidatos, ok(Elegido)),
    Elegido.codigo == 102,
    !.

test(resolver_por_nombre) :-
    candidatos_lista(Candidatos),
    nlu:resolver_candidato_previo("conducir", Candidatos, unico(Elegido)),
    Elegido.codigo == 101,
    !.

test(resolver_fuera_de_rango) :-
    candidatos_lista(Candidatos),
    nlu:resolver_candidato_previo("9", Candidatos, varios(Candidatos)),
    !.

test(resolver_sin_match) :-
    candidatos_lista(Candidatos),
    nlu:resolver_candidato_previo("pasaporte", Candidatos, no_match),
    !.

test(resolver_lista_vacia) :-
    \+ nlu:resolver_candidato_previo("1", [], _).

% ——————————————————————————————————————
% Modo NLU y preguntas
% ——————————————————————————————————————

test(modo_default_hybrid,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    unsetenv('CHITA_NLU_MODE'),
    nlu:modo_nlu(hybrid),
    !.

test(modo_rules,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    setenv('CHITA_NLU_MODE', 'rules'),
    nlu:modo_nlu(rules),
    !.

test(modo_llm_con_espacios_y_mayusculas,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    setenv('CHITA_NLU_MODE', ' LLM '),
    nlu:modo_nlu(llm),
    !.

test(modo_invalido_cae_a_hybrid,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    setenv('CHITA_NLU_MODE', 'otro'),
    nlu:modo_nlu(hybrid),
    !.

test(preguntas_llm_rules_nunca,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    setenv('CHITA_NLU_MODE', 'rules'),
    setenv('CHITA_PREGUNTAS_LLM', '1'),
    \+ nlu:preguntas_llm_habilitadas.

test(preguntas_llm_hybrid_apagadas,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    setenv('CHITA_NLU_MODE', 'hybrid'),
    setenv('CHITA_PREGUNTAS_LLM', '0'),
    \+ nlu:preguntas_llm_habilitadas.

test(preguntas_llm_hybrid_encendidas,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    setenv('CHITA_NLU_MODE', 'hybrid'),
    setenv('CHITA_PREGUNTAS_LLM', '1'),
    nlu:preguntas_llm_habilitadas,
    !.

test(preguntas_llm_en_modo_llm,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    setenv('CHITA_NLU_MODE', 'llm'),
    setenv('CHITA_PREGUNTAS_LLM', '0'),
    nlu:preguntas_llm_habilitadas,
    !.

:- end_tests(nlu).
