:- use_module(library(plunit)).
:- use_module('test_support.pl').

/** <module> Tests del contrato LLM (fase 2.2).

Cubren llm_json/3 (ok/error, nunca lanza), validacion de esquemas,
reintentos solo ante timeout/429/5xx, backoff configurable, circuit breaker
por proveedor y propagacion de max_tokens al request.
*/

% ——————————————————————————————————————
% Helpers
% ——————————————————————————————————————

llamadas_cantidad(N) :-
    test_support:mock_llm_llamadas(Llamadas),
    length(Llamadas, N).

:- begin_tests(llm).

% ——————————————————————————————————————
% Casos felices y parseo tolerante
% ——————————————————————————————————————

test(json_busqueda_ok, [ setup(test_support:setup_harness),
          cleanup(test_support:teardown_harness)
        ]) :-
    test_support:mock_llm_encolar(json(_{accion:"preguntar",
                                        tramite_id:null,
                                        tramite_nuevo:null,
                                        respuesta:"¿Cuál querés?"})),
    chatbot:llm_json([user-"hola"], busqueda, Resultado),
    Resultado = ok(D),
    D.accion == "preguntar",
    D.respuesta == "¿Cuál querés?",
    llamadas_cantidad(1),
    !.

test(json_con_fence_y_texto_alrededor, [ setup(test_support:setup_harness),
          cleanup(test_support:teardown_harness)
        ]) :-
    test_support:mock_llm_encolar(
        texto("Claro, acá va:\n```json\n{\"intent\":\"continuar\"}\n```\nlisto")),
    chatbot:llm_json([user-"mi dni es 123"], control, Resultado),
    Resultado = ok(D),
    D.intent == "continuar",
    !.

test(json_confirmacion_ok, [ setup(test_support:setup_harness),
          cleanup(test_support:teardown_harness)
        ]) :-
    test_support:mock_llm_encolar(json(_{intent:"confirmar_si"})),
    chatbot:llm_json([user-"dale"], confirmacion, Resultado),
    Resultado = ok(_{intent:"confirmar_si"}),
    !.

% ——————————————————————————————————————
% Respuestas invalidas: error, nunca excepcion
% ——————————————————————————————————————

test(json_no_json, [ setup(test_support:setup_harness),
          cleanup(test_support:teardown_harness)
        ]) :-
    test_support:mock_llm_encolar(texto("no entendí, ¿me repetís?")),
    chatbot:llm_json([user-"hola"], busqueda, Resultado),
    Resultado == error(respuesta_no_json),
    !.

test(json_esquema_invalido, [ setup(test_support:setup_harness),
          cleanup(test_support:teardown_harness)
        ]) :-
    test_support:mock_llm_encolar(json(_{accion:"comprar_pan"})),
    chatbot:llm_json([user-"hola"], busqueda, Resultado),
    Resultado == error(esquema_invalido(busqueda)),
    !.

test(json_intent_invalido, [ setup(test_support:setup_harness),
          cleanup(test_support:teardown_harness)
        ]) :-
    test_support:mock_llm_encolar(json(_{intent:"quizas"})),
    chatbot:llm_json([user-"no sé"], confirmacion, Resultado),
    Resultado == error(esquema_invalido(confirmacion)),
    !.

test(json_intent_vacio, [ setup(test_support:setup_harness),
          cleanup(test_support:teardown_harness)
        ]) :-
    test_support:mock_llm_encolar(json(_{intent:""})),
    chatbot:llm_json([user-"no sé"], control, Resultado),
    Resultado == error(esquema_invalido(control)),
    !.

test(json_esquema_desconocido, [ setup(test_support:setup_harness),
          cleanup(test_support:teardown_harness)
        ]) :-
    chatbot:llm_json([user-"hola"], otro_esquema, Resultado),
    Resultado == error(esquema_desconocido(otro_esquema)),
    llamadas_cantidad(0),
    !.

test(json_sin_provider, [ setup(test_support:setup_harness),
          cleanup(test_support:teardown_harness)
        ]) :-
    chatbot:retractall(current_provider(_)),
    chatbot:llm_json([user-"hola"], busqueda, Resultado),
    Resultado == error(sin_provider),
    test_support:mock_llm_encolar(json(_{accion:"preguntar"})),
    chatbot:set_provider(mock),
    !.

test(json_transporte_lanza_error_controlado, [ setup(test_support:setup_harness),
          cleanup(test_support:teardown_harness)
        ]) :-
    test_support:mock_llm_encolar(error(boom)),
    chatbot:llm_json([user-"hola"], busqueda, Resultado),
    Resultado = error(transporte(_)),
    !.

test(json_contenido_vacio, [ setup(test_support:setup_harness),
          cleanup(test_support:teardown_harness)
        ]) :-
    test_support:mock_llm_encolar(texto("")),
    chatbot:llm_json([user-"hola"], busqueda, Resultado),
    Resultado == error(respuesta_invalida),
    !.

% ——————————————————————————————————————
% Reintentos
% ——————————————————————————————————————

test(reintenta_timeout, [ setup(test_support:setup_harness),
          cleanup(test_support:teardown_harness)
        ]) :-
    setenv('CHITA_LLM_RETRIES', '1'),
    test_support:mock_llm_encolar_lista([timeout,
                                         json(_{intent:"pausar_tramite"})]),
    chatbot:llm_json([user-"después"], control, Resultado),
    Resultado = ok(_{intent:"pausar_tramite"}),
    llamadas_cantidad(2),
    !.

test(reintenta_429, [ setup(test_support:setup_harness),
          cleanup(test_support:teardown_harness)
        ]) :-
    setenv('CHITA_LLM_RETRIES', '1'),
    Invalida = json(_{intent:"continuar"}),
    test_support:mock_llm_encolar_lista([http(429, texto("lento")),
                                         Invalida]),
    chatbot:llm_json([user-"sigo"], control, Resultado),
    Resultado = ok(_{intent:"continuar"}),
    llamadas_cantidad(2),
    !.

test(reintenta_500_hasta_agotar, [ setup(test_support:setup_harness),
          cleanup(test_support:teardown_harness)
        ]) :-
    setenv('CHITA_LLM_RETRIES', '1'),
    test_support:mock_llm_encolar_lista([http(500, texto("error")),
                                         http(500, texto("error"))]),
    chatbot:llm_json([user-"hola"], busqueda, Resultado),
    Resultado == error(llm_http_status(500)),
    llamadas_cantidad(2),
    !.

test(no_reintenta_400, [ setup(test_support:setup_harness),
          cleanup(test_support:teardown_harness)
        ]) :-
    setenv('CHITA_LLM_RETRIES', '3'),
    test_support:mock_llm_encolar(http(400, texto("petición inválida"))),
    chatbot:llm_json([user-"hola"], busqueda, Resultado),
    Resultado == error(llm_http_status(400)),
    llamadas_cantidad(1),
    !.

test(sin_reintentos_por_env, [ setup(test_support:setup_harness),
          cleanup(test_support:teardown_harness)
        ]) :-
    setenv('CHITA_LLM_RETRIES', '0'),
    test_support:mock_llm_encolar(timeout),
    chatbot:llm_json([user-"hola"], busqueda, Resultado),
    Resultado = error(transporte(_)),
    llamadas_cantidad(1),
    !.

% ——————————————————————————————————————
% Circuit breaker
% ——————————————————————————————————————

test(circuito_abre_tras_fallas, [ setup(test_support:setup_harness),
          cleanup(test_support:teardown_harness)
        ]) :-
    setenv('CHITA_LLM_FAILS', '2'),
    test_support:mock_llm_encolar_lista([http(500, texto("a")),
                                         http(500, texto("b")),
                                         json(_{accion:"preguntar"})]),
    chatbot:llm_json([user-"uno"], busqueda, R1),
    R1 == error(llm_http_status(500)),
    chatbot:llm_json([user-"dos"], busqueda, R2),
    R2 == error(llm_http_status(500)),
    chatbot:llm_json([user-"tres"], busqueda, R3),
    R3 = error(circuito_abierto(mock)),
    llamadas_cantidad(2),
    !.

test(exito_resetea_fallas, [ setup(test_support:setup_harness),
          cleanup(test_support:teardown_harness)
        ]) :-
    setenv('CHITA_LLM_FAILS', '2'),
    test_support:mock_llm_encolar_lista([http(500, texto("a")),
                                         json(_{intent:"continuar"}),
                                         http(500, texto("b")),
                                         json(_{intent:"ambiguo"})]),
    chatbot:llm_json([user-"uno"], control, R1),
    R1 == error(llm_http_status(500)),
    chatbot:llm_json([user-"dos"], control, R2),
    R2 = ok(_{intent:"continuar"}),
    chatbot:llm_json([user-"tres"], control, R3),
    R3 == error(llm_http_status(500)),
    chatbot:llm_json([user-"cuatro"], control, R4),
    R4 = ok(_{intent:"ambiguo"}),
    llamadas_cantidad(4),
    !.

test(reiniciar_circuito_lo_cierra, [ setup(test_support:setup_harness),
          cleanup(test_support:teardown_harness)
        ]) :-
    setenv('CHITA_LLM_FAILS', '1'),
    test_support:mock_llm_encolar_lista([http(500, texto("a")),
                                         json(_{accion:"preguntar"})]),
    chatbot:llm_json([user-"uno"], busqueda, R1),
    R1 == error(llm_http_status(500)),
    chatbot:llm_reiniciar_circuito,
    chatbot:llm_json([user-"dos"], busqueda, R2),
    R2 = ok(_{accion:"preguntar"}),
    llamadas_cantidad(2),
    !.

test(circuito_expirado_permite_llamar, [ setup(test_support:setup_harness),
          cleanup(test_support:teardown_harness)
        ]) :-
    setenv('CHITA_LLM_FAILS', '1'),
    setenv('CHITA_LLM_COOLDOWN', '1'),
    test_support:mock_llm_encolar(http(500, texto("a"))),
    chatbot:llm_json([user-"uno"], busqueda, R1),
    R1 == error(llm_http_status(500)),
    sleep(1.1),
    test_support:mock_llm_encolar(json(_{accion:"preguntar"})),
    chatbot:llm_json([user-"dos"], busqueda, R2),
    R2 = ok(_{accion:"preguntar"}),
    !.

% ——————————————————————————————————————
% Configuracion y request
% ——————————————————————————————————————

test(max_tokens_en_request, [ setup(test_support:setup_harness),
          cleanup(test_support:teardown_harness)
        ]) :-
    setenv('CHITA_LLM_MAX_TOKENS', '77'),
    test_support:mock_llm_encolar(json(_{accion:"preguntar"})),
    chatbot:llm_json([user-"hola"], busqueda, ok(_)),
    test_support:mock_llm_llamadas([llamada(mock, JSONDICT)]),
    get_dict(max_tokens, JSONDICT, 77),
    get_dict(messages, JSONDICT, [_]),
    get_dict(response_format, JSONDICT, _{type:"json_object"}),
    !.

test(config_defaults, [ setup(test_support:setup_harness),
          cleanup(test_support:teardown_harness)
        ]) :-
    forall(member(Nombre, ['CHITA_LLM_TIMEOUT', 'CHITA_LLM_RETRIES',
                           'CHITA_LLM_BACKOFF_MS', 'CHITA_LLM_FAILS',
                           'CHITA_LLM_COOLDOWN', 'CHITA_LLM_MAX_TOKENS']),
           catch(unsetenv(Nombre), _, true)),
    chatbot:llm_timeout(15),
    chatbot:llm_reintentos(1),
    chatbot:llm_backoff_ms(500),
    chatbot:llm_fails(3),
    chatbot:llm_cooldown(60),
    chatbot:llm_max_tokens(300),
    !.

test(config_invalida_cae_a_default, [ setup(test_support:setup_harness),
          cleanup(test_support:teardown_harness)
        ]) :-
    setenv('CHITA_LLM_RETRIES', 'no_es_numero'),
    setenv('CHITA_LLM_TIMEOUT', '-3'),
    chatbot:llm_reintentos(1),
    chatbot:llm_timeout(15),
    !.

:- end_tests(llm).
