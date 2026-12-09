:- use_module(library(plunit)).
:- use_module('../gramatica.pl').

/** <module> Tests de regresion de gramatica.pl (fase 2.1).

Fijan el vocabulario cerrado que resolvio la fase 1: numeros (digitos y
letras), fechas, booleanos, despedidas y opciones.  No usan DB, red ni LLM.
*/

opciones_turno([opcion("G", "General"), opcion("E", "Especialista")]).

opciones_licencia([opcion("A", "licencia de conducir"),
                   opcion("B", "licencia de moto")]).

:- begin_tests(gramatica).

% ——————————————————————————————————————
% Numeros
% ——————————————————————————————————————

test(numero_con_guiones) :-
    gramatica:extraer_dato("numero", [], "20-12345678-9", ok("20123456789")),
    !.

test(numero_en_letras_miles) :-
    gramatica:extraer_dato("numero", [], "dos mil veinte", ok("2020")),
    !.

test(numero_en_letras_veintidos) :-
    gramatica:extraer_dato("numero", [], "veintidós", ok("22")),
    !.

test(numero_en_letras_decena_y_unidad) :-
    gramatica:extraer_dato("numero", [], "treinta y cinco", ok("35")),
    !.

test(numero_con_relleno) :-
    gramatica:extraer_dato("numero", [], "mi dni es 20123456789", ok("20123456789")),
    !.

test(numero_ambiguo) :-
    gramatica:extraer_dato("numero", [], "20 y 30", error(ambiguo(numero))),
    !.

test(numero_invalido) :-
    gramatica:extraer_dato("numero", [], "pasaporte", error(tipo_esperado(numero))),
    !.

test(extraer_respuesta_por_tipo_compatible) :-
    gramatica:extraer_respuesta_por_tipo("numero", "20-12345678-9", "20123456789"),
    !.

% ——————————————————————————————————————
% Fechas
% ——————————————————————————————————————

test(fecha_texto) :-
    gramatica:extraer_dato("fecha", [], "5 de noviembre de 2020", ok("5/11/2020")),
    !.

test(fecha_iso) :-
    gramatica:extraer_dato("fecha", [], "2026-11-05", ok("5/11/2026")),
    !.

test(fecha_invalida) :-
    gramatica:extraer_dato("fecha", [], "31/02/2026", error(fecha_invalida)),
    !.

test(fecha_incompleta) :-
    gramatica:extraer_dato("fecha", [], "5/11", error(tipo_esperado(fecha))),
    !.

test(fecha_bisiesto) :-
    gramatica:extraer_dato("fecha", [], "29/02/2024", ok("29/2/2024")),
    gramatica:extraer_dato("fecha", [], "29/02/2023", error(fecha_invalida)),
    !.

% ——————————————————————————————————————
% Booleanos
% ——————————————————————————————————————

test(booleano_frase_larga) :-
    gramatica:extraer_dato("booleano", [], "necesito un turno",
                           error(ambiguo(booleano))),
    !.

test(booleano_palabra_suelta) :-
    gramatica:extraer_dato("booleano", [], "turno", error(ambiguo(booleano))),
    !.

test(booleano_ambiguo_explicito) :-
    gramatica:extraer_dato("booleano", [], "no sé", error(ambiguo(booleano))),
    gramatica:extraer_dato("booleano", [], "tal vez", error(ambiguo(booleano))),
    !.

test(booleano_si) :-
    gramatica:extraer_dato("booleano", [], "sí", ok("si")),
    !.

test(booleano_no) :-
    gramatica:extraer_dato("booleano", [], "no", ok("no")),
    !.

% ——————————————————————————————————————
% Despedidas
% ——————————————————————————————————————

test(despedida_sola) :-
    gramatica:es_despedida("gracias"),
    !.

test(despedida_no_corta_la_frase) :-
    \+ gramatica:es_despedida("gracias, quiero sacar turno").

test(despedida_variantes) :-
    gramatica:es_despedida("chau"),
    gramatica:es_despedida("hasta luego"),
    !.

% ——————————————————————————————————————
% Opciones
% ——————————————————————————————————————

test(opcion_por_indice) :-
    opciones_turno(Opciones),
    gramatica:extraer_dato("texto", Opciones, "1", ok("G")),
    !.

test(opcion_por_indice_con_palabra) :-
    opciones_turno(Opciones),
    gramatica:extraer_dato("texto", Opciones, "opcion 2", ok("E")),
    !.

test(opcion_por_etiqueta) :-
    opciones_turno(Opciones),
    gramatica:extraer_dato("texto", Opciones, "General", ok("G")),
    !.

test(opcion_por_valor) :-
    opciones_turno(Opciones),
    gramatica:extraer_dato("texto", Opciones, "G", ok("G")),
    !.

test(opcion_parcial_por_tokens) :-
    Opciones = [opcion("A", "licencia de conducir")],
    gramatica:extraer_dato("texto", Opciones, "conducir", ok("A")),
    !.

test(opcion_ambigua) :-
    opciones_licencia(Opciones),
    gramatica:extraer_dato("texto", Opciones, "licencia",
                           error(ambiguo(opciones))),
    !.

test(opcion_invalida) :-
    opciones_turno(Opciones),
    gramatica:extraer_dato("texto", Opciones, "bici", error(opcion_invalida)),
    !.

test(opcion_dos_argumentos_devuelve_valor) :-
    Opciones = [opcion("D", "Discapacidad")],
    gramatica:extraer_dato("texto", Opciones, "Discapacidad", ok("D")),
    !.

:- end_tests(gramatica).
