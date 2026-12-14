:- module(test_support, [
			      setup_harness/0,
			      teardown_harness/0,

			      turno/2,
			      turno/3,
			      turno_crudo/2,
			      turno_crudo/3,
			      usuario_test/1,
			      fase_actual/1,
			      fase_actual/2,
			      estado_actual/3,
			      historial_de/2,

			      db_path/1,
			      cache_path/1,

			      cargar_fixtures/0,
			      limpiar_fixtures/0,
			      codigo_fixture/2,

			      mock_llm_encolar/1,
			      mock_llm_encolar_lista/1,
			      mock_llm_limpiar/0,
			      mock_llm_llamadas/1,

			      encolar_hook_dialogo/1,
			      hook_dialogo_limpiar/0,
			      exportacion_fallida/0,
			      exportaciones/1,
			      exportaciones_limpiar/0,

			      contador_iniciar/0,
			      contador_valor/1,
			      contador_una_vez/0,
			      contador_muchas/1,
			      contador_concurrente/2
			  ]).

/** <module> Soporte para los tests de Chita.

Objetivo: que un test de FSM pueda correr offline, en un proceso swipl
separado, sin tocar chatbot.db, pregunta_cache.pl ni logs/.

Aislamiento:
  - CHITA_DB y CHITA_CACHE_FILE apuntan a un directorio temporal por test.
  - El catalogo se reemplaza por los fixtures en memoria.
  - El LLM se intercepta con llm_transporte_hook/4 y una cola de respuestas.
  - La exportacion a Kafka se intercepta con exportar_tramite_hook/5.

Por defecto el modo NLU es rules, para que los tests sean deterministas.  Un
test que necesite el fallback hibrido puede hacer
setenv('CHITA_NLU_MODE', 'hybrid') despues de setup_harness y encolar la
respuesta del LLM con mock_llm_encolar/1.

Uso tipico en un test PLUnit.  El setup/cleanup va por test, no en
begin_tests/2: las opciones de begin_tests corren una sola vez para toda la
unidad y dejarian estado compartido entre tests.

    :- begin_tests(mi_unidad).

    test(algo,
         [ setup(test_support:setup_harness),
           cleanup(test_support:teardown_harness)
         ]) :-
        test_support:turno("hola", R),
        ...

    :- end_tests(mi_unidad).
*/

:- use_module(library(filesex), [delete_directory_and_contents/1]).
:- use_module(library(json), [atom_json_dict/3]).
:- use_module(library(uuid), [uuid/1]).

:- use_module('../persistencia.pl').
:- use_module('../chatbot.pl').
:- use_module('../tramite_json.pl').
:- use_module('fixtures.pl').

:- dynamic harness_dir/1.
:- dynamic env_previo/2.
:- dynamic mock_llm_respuesta/1.
:- dynamic mock_llm_llamada/2.
:- dynamic exportacion/5.
:- dynamic exportacion_fallida/0.
:- dynamic dialogo_hook/1.
:- dynamic contador_prueba/1.

:- multifile chatbot:llm_transporte_hook/4.
:- multifile chatbot:exportar_tramite_hook/5.
:- multifile chatbot:dialogo_test_hook/1.

% El hook del LLM consume la cola FIFO.  Si no hay respuestas, falla de forma
% ruidosa (el resolver de turno cae a su fallback determinista).
chatbot:llm_transporte_hook(Provider, JSONDICT, Reply, Status) :-
    mock_llm_siguiente(Provider, JSONDICT, Reply, Status).

% El hook de exportacion captura el payload y evita llamar al bridge de Kafka.
% Los tests de robustez pueden activar exportacion_fallida/0 para simular que
% el motor no responde.
chatbot:exportar_tramite_hook(UserID, Tramite, TramiteID, Token, Contexto) :-
    (   exportacion_fallida
    ->  throw(error(exportacion_fallida(kafka), contexto(test_support)))
    ;   assertz(exportacion(UserID, Tramite, TramiteID, Token, Contexto))
    ).

% Hook de concurrencia: consume una goal de la cola.  Las goals corren con el
% mutex del usuario tomado, justo despues de leer el estado.
chatbot:dialogo_test_hook(_UserID) :-
    retract(dialogo_hook(Goal)),
    call(Goal).

encolar_hook_dialogo(Goal) :-
    assertz(dialogo_hook(Goal)).

hook_dialogo_limpiar :-
    retractall(dialogo_hook(_)).


% ——————————————————————————————————————
% Contador para el test de exclusion mutua
% ——————————————————————————————————————

% Vive en este modulo (no en el modulo del test) para que PLUnit no lo
% reubique: los cuerpos de test corren calificados al modulo de la unidad.
contador_iniciar :-
    retractall(contador_prueba(_)),
    assertz(contador_prueba(0)).

contador_valor(V) :-
    contador_prueba(V).

% Lectura + pausa + escritura: sin mutex, los hilos pierden actualizaciones.
contador_una_vez :-
    retract(contador_prueba(V0)),
    sleep(0.001),
    V is V0 + 1,
    assertz(contador_prueba(V)).

contador_muchas(0) :-
    !.
contador_muchas(N) :-
    chatbot:con_usuario("usuario_mutex", contador_una_vez),
    N1 is N - 1,
    contador_muchas(N1).

%!  contador_concurrente(+Hilos, +Veces) is det.
%
%   Lanza Hilos threads, cada uno incrementando Veces bajo el mutex del
%   usuario, y espera a que terminen.  Falla si algun thread fallo.
contador_concurrente(Hilos, Veces) :-
    contador_iniciar,
    findall(Id,
            (   between(1, Hilos, _),
                thread_create(contador_muchas(Veces), Id, [])
            ),
            Ids),
    maplist(esperar_thread, Ids).

esperar_thread(Id) :-
    thread_join(Id, Estado),
    Estado == true.


% ——————————————————————————————————————
% Ciclo de vida
% ——————————————————————————————————————

setup_harness :-
    catch(teardown_harness, _, true),
    guardar_env('CHITA_DB'),
    guardar_env('CHITA_CACHE_FILE'),
    guardar_env('CHITA_NLU_MODE'),
    guardar_env('CHITA_PREGUNTAS_LLM'),
    guardar_env('CHITA_HIST_MAX'),
    guardar_env('CHITA_LLM_TIMEOUT'),
    guardar_env('CHITA_LLM_RETRIES'),
    guardar_env('CHITA_LLM_BACKOFF_MS'),
    guardar_env('CHITA_LLM_FAILS'),
    guardar_env('CHITA_LLM_COOLDOWN'),
    guardar_env('CHITA_LLM_MAX_TOKENS'),
    guardar_env('CHITA_METRICAS'),
    crear_dir_harness(Dir),
    assertz(harness_dir(Dir)),
    db_de(Dir, Db),
    cache_de(Dir, Cache),
    setenv('CHITA_DB', Db),
    setenv('CHITA_CACHE_FILE', Cache),
    setenv('CHITA_NLU_MODE', 'rules'),
    setenv('CHITA_PREGUNTAS_LLM', '0'),
    catch(unsetenv('CHITA_HIST_MAX'), _, true),
    setenv('CHITA_LLM_TIMEOUT', '5'),
    setenv('CHITA_LLM_RETRIES', '0'),
    setenv('CHITA_LLM_BACKOFF_MS', '0'),
    setenv('CHITA_LLM_FAILS', '1000'),
    setenv('CHITA_LLM_COOLDOWN', '60'),
    setenv('CHITA_LLM_MAX_TOKENS', '300'),
    catch(unsetenv('CHITA_METRICAS'), _, true),
    catch(chatbot:set_provider(mock), _, true),
    catch(chatbot:llm_reiniciar_circuito, _, true),
    observabilidad:reiniciar,
    persistencia:init_db(Db),
    cargar_fixtures,
    limpiar_cache,
    mock_llm_limpiar,
    hook_dialogo_limpiar,
    exportaciones_limpiar.

teardown_harness :-
    catch(persistencia:detach_db, _, true),
    catch(chatbot:llm_reiniciar_circuito, _, true),
    observabilidad:reiniciar,
    limpiar_fixtures,
    limpiar_cache,
    mock_llm_limpiar,
    hook_dialogo_limpiar,
    exportaciones_limpiar,
    (   retract(harness_dir(Dir))
    ->  catch(delete_directory_and_contents(Dir), _, true)
    ;   true
    ),
    restaurar_env.

crear_dir_harness(Dir) :-
    (   getenv('TMPDIR', Base),
        Base \== ''
    ->  true
    ;   Base = '/tmp'
    ),
    uuid(U),
    atomic_list_concat([Base, '/chita-test-', U], Dir),
    make_directory(Dir).

db_de(Dir, Db) :-
    atomic_list_concat([Dir, '/chatbot.db'], Db).

cache_de(Dir, Cache) :-
    atomic_list_concat([Dir, '/pregunta_cache.pl'], Cache).

db_path(Db) :-
    getenv('CHITA_DB', Db).

cache_path(Cache) :-
    getenv('CHITA_CACHE_FILE', Cache).

guardar_env(Nombre) :-
    (   getenv(Nombre, Valor)
    ->  assertz(env_previo(Nombre, definido(Valor)))
    ;   assertz(env_previo(Nombre, sin_definir))
    ).

restaurar_env :-
    forall(retract(env_previo(Nombre, Estado)),
           (   Estado == sin_definir
           ->  catch(unsetenv(Nombre), _, true)
           ;   Estado = definido(Valor),
               catch(setenv(Nombre, Valor), _, true)
           )).


% ——————————————————————————————————————
% Catalogo de prueba
% ——————————————————————————————————————

cargar_fixtures :-
    limpiar_fixtures,
    forall(fixtures:fixture_tramite(Codigo, Nombre, Descripcion, Motor),
           assertz(tramite_json:tramite_codigo_nombre_descripcion_motor(
                       Codigo, Nombre, Descripcion, Motor))),
    forall(fixtures:fixture_flujo(Codigo, Pasos),
           assertz(tramite_json:flujo_tramite_codigo_pasos(Codigo, Pasos))).

limpiar_fixtures :-
    retractall(tramite_json:tramite_codigo_nombre_descripcion_motor(_, _, _, _)),
    retractall(tramite_json:flujo_tramite_codigo_pasos(_, _)).

codigo_fixture(Clave, Codigo) :-
    fixtures:fixture_codigo(Clave, Codigo).

limpiar_cache :-
    retractall(chatbot:pregunta_cache(_, _, _, _)).


% ——————————————————————————————————————
% Driver de conversacion
% ——————————————————————————————————————

usuario_test("usuario_test").

turno(Texto, Respuesta) :-
    usuario_test(UserID),
    turno(UserID, Texto, Respuesta).

turno(UserID, Texto, Respuesta) :-
    texto_normalizado(Texto, Normalizado),
    chatbot:dialogo(UserID, Normalizado, Respuesta0),
    texto_de(Respuesta0, Respuesta),
    (   sub_string(Respuesta, _, _, _, "problema interno")
    ->  throw(error(dialogo_error_interno, Respuesta))
    ;   true
    ).

%!  turno_crudo(+Texto, -Respuesta) is det.
%
%   Igual que turno/2 pero no falla cuando el dialogo responde con el mensaje
%   de error interno.  Se usa para probar que un error de catalogo conserva el
%   estado en vez de cortar la conversacion.
turno_crudo(Texto, Respuesta) :-
    usuario_test(UserID),
    turno_crudo(UserID, Texto, Respuesta).

%!  turno_crudo(+UserID, +Texto, -Respuesta) is det.
turno_crudo(UserID, Texto, Respuesta) :-
    texto_normalizado(Texto, Normalizado),
    chatbot:dialogo(UserID, Normalizado, Respuesta0),
    texto_de(Respuesta0, Respuesta).

fase_actual(Fase) :-
    usuario_test(UserID),
    fase_actual(UserID, Fase).

fase_actual(UserID, Fase) :-
    (   persistencia:estado(UserID, Fase0, _, _)
    ->  Fase = Fase0
    ;   Fase = none
    ).

estado_actual(UserID, Fase, Contexto) :-
    persistencia:estado(UserID, Fase, Contexto, _).

historial_de(UserID, Historia) :-
    persistencia:estado(UserID, _, Contexto, _),
    get_dict(historia, Contexto, Historia).

texto_normalizado(Texto, Normalizado) :-
    (   string(Texto)
    ->  S = Texto
    ;   atom_string(Texto, S)
    ),
    string_lower(S, Normalizado).

texto_de(Texto, String) :-
    (   string(Texto)
    ->  String = Texto
    ;   atom(Texto)
    ->  atom_string(Texto, String)
    ;   format(string(String), "~w", [Texto])
    ).


% ——————————————————————————————————————
% LLM falso
% ——————————————————————————————————————

%!  mock_llm_encolar(+Respuesta) is det.
%
%   Respuesta puede ser:
%     texto(String)          contenido plano del assistant
%     json(Dict)             Dict serializado como contenido JSON
%     choices(Dict)          respuesta cruda estilo OpenAI
%     http(Status, Spec)     misma respuesta pero con Status HTTP
%     timeout                simula timeout del transporte
%     error(Term)            lanza Term
mock_llm_encolar(Respuesta) :-
    assertz(mock_llm_respuesta(Respuesta)).

mock_llm_encolar_lista([]).
mock_llm_encolar_lista([Respuesta|Resto]) :-
    mock_llm_encolar(Respuesta),
    mock_llm_encolar_lista(Resto).

mock_llm_limpiar :-
    retractall(mock_llm_respuesta(_)),
    retractall(mock_llm_llamada(_, _)).

mock_llm_llamadas(Llamadas) :-
    findall(llamada(Provider, JSONDICT),
            mock_llm_llamada(Provider, JSONDICT),
            Llamadas).

mock_llm_siguiente(Provider, JSONDICT, Reply, Status) :-
    assertz(mock_llm_llamada(Provider, JSONDICT)),
    (   retract(mock_llm_respuesta(Especificacion))
    ->  respuesta_a_transporte(Especificacion, Reply, Status)
    ;   throw(error(mock_sin_respuesta, contexto(Provider)))
    ).

respuesta_a_transporte(texto(Texto), Reply, 200) :-
    !,
    Reply = _{choices: [_{message: _{content: Texto}}]}.
respuesta_a_transporte(json(Dict), Reply, 200) :-
    !,
    atom_json_dict(Atom, Dict, []),
    atom_string(Atom, Texto),
    Reply = _{choices: [_{message: _{content: Texto}}]}.
respuesta_a_transporte(choices(Dict), Dict, 200) :-
    !.
respuesta_a_transporte(http(Status, Especificacion), Reply, Status) :-
    !,
    respuesta_a_transporte(Especificacion, Reply, _).
respuesta_a_transporte(timeout, _, _) :-
    !,
    throw(error(timeout_error(mock_llm, 0), _)).
respuesta_a_transporte(error(Error), _, _) :-
    !,
    throw(Error).
respuesta_a_transporte(Dict, Dict, 200) :-
    is_dict(Dict),
    !.
respuesta_a_transporte(Texto, Reply, 200) :-
    (   string(Texto)
    ;   atom(Texto)
    ),
    !,
    Reply = _{choices: [_{message: _{content: Texto}}]}.
respuesta_a_transporte(Otro, _, _) :-
    throw(error(mock_respuesta_invalida(Otro), _)).


% ——————————————————————————————————————
% Exportacion a Kafka falsa
% ——————————————————————————————————————

exportaciones(Exportaciones) :-
    findall(exportacion(UserID, Tramite, TramiteID, Token, Contexto),
            exportacion(UserID, Tramite, TramiteID, Token, Contexto),
            Exportaciones).

exportaciones_limpiar :-
    retractall(exportacion(_, _, _, _, _)),
    retractall(exportacion_fallida).
