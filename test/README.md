# Tests offline de Chita

Suite PLUnit de SWI-Prolog que corre **sin red**, en segundos y sin tocar los
datos reales: ni `chatbot.db`, ni `pregunta_cache.pl`, ni `logs/`.

## Requisitos y comandos

- SWI-Prolog con `library(plunit)` (y `library(http)`, `library(persistency)`).
  `./chita.sh doctor` verifica `library(plunit)`.
- No hace falta levantar Flask, Kafka, el bridge A2A ni el servidor Prolog.

```bash
./chita.sh test               # toda la suite
./chita.sh test golden        # solo una unidad
./chita.sh test fsm           # otra unidad
```

Invocación directa, equivalente:

```bash
swipl -q -f none test/run_tests.pl
swipl -q -f none test/run_tests.pl golden
```

`test/run_tests.pl` descubre automáticamente todo `test/*_test.pl` y devuelve
exit code 0 si todo pasa, 1 si alguna unidad falla o no compila.

## Layout

| Archivo | Rol |
|---|---|
| `test/run_tests.pl` | Entrypoint: carga `*_test.pl` y corre una unidad o todas |
| `test/test_support.pl` | Harness de aislamiento, driver de turnos, mocks y hooks |
| `test/fixtures.pl` | Catálogo mínimo de trámites y flujos en memoria |
| `test/gramatica_test.pl` | Unidad `gramatica`: números, fechas, booleanos, opciones, actos |
| `test/nlu_test.pl` | Unidad `nlu`: actos, matching, shortlist, selección y modos |
| `test/fsm_test.pl` | Unidad `fsm`: flujo completo, pausa/continuación, cancelación, despedida, A2A |
| `test/cache_test.pl` | Unidad `cache`: archivo corrupto, versionado, escritura atómica |
| `test/harness_test.pl` | Unidad `harness`: smoke del aislamiento de DB, caché, catálogo, LLM y Kafka |
| `test/llm_test.pl` | Unidad `llm`: `llm_json/3`, esquemas, reintentos, circuit breaker, request |
| `test/concurrencia_test.pl` | Unidad `concurrencia`: mutex por usuario, historial acotado, export tolerante, validadores HTTP |
| `test/observabilidad_test.pl` | Unidad `observabilidad`: contadores, `[METRICA]`, `con_tiempo/2` |
| `test/golden_test.pl` | Unidad `golden`: conversaciones completas curadas y anonimizadas |

### Matriz de unidades

| Unidad | Cubre | DB | Red | LLM |
|---|---|---|---|---|
| `gramatica` | parsers DCG puros | no | no | no |
| `nlu` | decisión determinista y shortlist | no | no | no |
| `fsm` | máquina de estados del diálogo | temporal | no | no |
| `cache` | persistencia de preguntas | temporal | no | no |
| `harness` | aislamiento del banco de pruebas | temporal | no | mock |
| `llm` | contrato y robustez del LLM | temporal | no | mock |
| `concurrencia` | locks, historial, exportación, HTTP | temporal | no | no |
| `observabilidad` | contadores y métricas | temporal | no | mock |
| `golden` | conversaciones end-to-end | temporal | no | mock |

“DB temporal” significa que `setup_harness/0` crea un SQLite descartable en un
directorio temporal por test; nunca se abre el `chatbot.db` real. Los tests
marcados con “mock” no usan red: el LLM se intercepta con el hook
`llm_transporte_hook/4`.

Los scripts `testurl.pl` y `test_url_asincronico.pl` de la raíz son pruebas
manuales contra servicios levantados; no forman parte de esta suite.

## Aislamiento

`setup_harness/0` (una vez por test, nunca en las opciones de
`begin_tests/2`) hace lo siguiente:

- Guarda las variables de entorno que va a tocar y las restaura en
  `teardown_harness/0`.
- Crea un directorio temporal `chita-test-<uuid>` bajo `TMPDIR` (o `/tmp`) y
  apunta `CHITA_DB` y `CHITA_CACHE_FILE` a archivos dentro de ese directorio.
- Fija `CHITA_NLU_MODE=rules`, `CHITA_PREGUNTAS_LLM=0`, timeouts/retries de
  LLM chicos y sin `CHITA_METRICAS`; guarda el proveedor actual y lo cambia a
  `mock`.
- Reinicia el circuit breaker de LLM y los contadores de observabilidad.
- Reemplaza el catálogo vivo (`tramite_json`) por los hechos de
  `fixtures.pl` en memoria.
- Limpia la caché en memoria, la cola del LLM, la cola de hooks y las
  exportaciones capturadas.

`teardown_harness/0` desconecta la DB, limpia fixtures/caché/colas y borra el
directorio temporal, aun si el test falló.

Cuidados al escribir tests:

- Todos los archivos `*_test.pl` se cargan en el módulo `user`. **Prefijá los
  helpers locales** (por ejemplo `golden_*`) para que no colisionen entre
  archivos (`iniciar_licencia/0` ya existe en `fsm_test.pl`).
- PLUnit ejecuta los cuerpos de test calificados al módulo de la unidad. Los
  hechos dinámicos de prueba deben vivir en `test_support.pl` (como
  `contador_prueba/1`) o asertearse con calificación explícita.
- Poné `setup(test_support:setup_harness)` y
  `cleanup(test_support:teardown_harness)` en cada `test/2`, no en
  `begin_tests/2`: las opciones de `begin_tests` corren una sola vez para toda
  la unidad y dejarían estado compartido.

## API del harness (`test_support.pl`)

| Predicado | Para qué |
|---|---|
| `setup_harness/0`, `teardown_harness/0` | Aislamiento y limpieza por test |
| `turno/2`, `turno/3` | Envía un texto al diálogo (`dialogo/3`). `turno/3` recibe `UserID`; `turno/2` usa `usuario_test/1` |
| `turno_crudo/2`, `turno_crudo/3` | Igual que `turno`, pero devuelve la respuesta aunque sea el mensaje de “problema interno” (para probar errores) |
| `usuario_test/1` | UserID fijo `"usuario_test"` |
| `fase_actual/1`, `fase_actual/2` | Fase persistida del usuario o `none` |
| `estado_actual/3`, `historial_de/2` | Contexto/historial persistido |
| `db_path/1`, `cache_path/1` | Rutas temporales vigentes |
| `cargar_fixtures/0`, `limpiar_fixtures/0`, `codigo_fixture/2` | Catálogo de prueba y alias (`lic`, `turno_medico`, …) |
| `mock_llm_encolar/1`, `mock_llm_encolar_lista/1`, `mock_llm_limpiar/0` | Cola FIFO de respuestas del LLM |
| `mock_llm_llamadas/1` | Lista `llamada(Provider, JSONDict)` de llamadas consumidas |
| `encolar_hook_dialogo/1`, `hook_dialogo_limpiar/0` | Goal que se ejecuta dentro del mutex, tras leer el estado (para interleavings) |
| `exportacion_fallida/0` | Hace fallar la exportación a Kafka simulada |
| `exportaciones/1`, `exportaciones_limpiar/0` | Exportaciones capturadas `exportacion(UserID, Tramite, TramiteID, Token, Contexto)` |
| `contador_iniciar/0`, `contador_valor/1`, `contador_concurrente/2`, … | Contadores para tests de concurrencia |

### Mock del LLM

`mock_llm_encolar/1` acepta:

- `texto(String)` — contenido plano del assistant
- `json(Dict)` — dict serializado como contenido JSON (lo que usa `llm_json/3`)
- `choices(Dict)` — respuesta cruda estilo OpenAI
- `http(Status, Spec)` — misma respuesta con otro status HTTP
- `timeout` — simula timeout del transporte
- `error(Term)` — lanza `Term`

Si se agota la cola y el diálogo consulta al LLM, el hook lanza
`mock_sin_respuesta` de forma ruidosa; el fallback determinista puede seguir
respondiendo, pero el test que espera una llamada debe encolar la respuesta.
Para verificar que un flujo no llamó al LLM:

```prolog
test_support:mock_llm_llamadas([])
```

Para fijar el modo NLU en un test, hacelo **después** de `setup_harness`
(el harness fuerza `rules`):

```prolog
setenv('CHITA_NLU_MODE', 'hybrid')
```

## Seams (hooks)

`chatbot.pl` declara estos predicados `multifile` para interceptar salidas en
tests sin tocar la lógica de producción:

| Hook | Firma | Uso en tests |
|---|---|---|
| `chatbot:llm_transporte_hook/4` | `(Provider, JSONDICT, Reply, Status)` | Consume la cola de `mock_llm_encolar/1`; evita HTTP al LLM |
| `chatbot:exportar_tramite_hook/5` | `(UserID, Tramite, TramiteID, Token, Contexto)` | Captura la exportación en memoria; evita Kafka |
| `chatbot:dialogo_test_hook/1` | `(UserID)` | Goal encolado que corre con el mutex tomado para forzar interleavings |

En producción ningún hook tiene cláusulas; `exportar_tramite/5` cae al envío
real a Kafka/HTTP sólo si el hook falla.

## Fixtures

`fixtures.pl` define un catálogo mínimo en memoria con la misma forma que
carga `tramite_json.pl`:

| Clave | Código | Nombre | Comportamiento |
|---|---|---|---|
| `lic` | 101 | licencia de conducir | automatizado; flujo DNI (número) + fecha de nacimiento |
| `turno_medico` | 102 | turno medico | automatizado; flujo booleano + opción `G`/`E` |
| `libre_escobar` | 103 | libre deuda municipio de escobar | no automatizado, sin pasos |
| `libre_pilar` | 104 | libre deuda municipio de pilar | no automatizado, sin pasos |
| `cert_nacimiento` | 105 | certificado de nacimiento | no automatizado, sin pasos |

Para agregar un fixture:

1. Agregá `fixture_codigo(clave, Codigo)` con un código entero (la persistencia
   declara `tramite:integer`; un átomo haría fallar `dato_tramite/5`).
2. Agregá `fixture_tramite(Codigo, Nombre, Descripcion, DictMotor)`. Claves
   relevantes del dict: `codigochita`, `'Automatizado'`, `'Descripcion'`,
   `asincronico`, `loginNecesario`, `entidad`, `categoria`.
3. Agregá `fixture_flujo(Codigo, Pasos)`; cada paso es
   `paso(Id, Nombre, Pregunta, Tipo, Opciones)` con `Tipo` en `"numero"`,
   `"fecha"`, `"booleano"` o `"texto"` (con `opcion(Valor, Etiqueta)` si
   corresponde). Los trámites no automatizados llevan `[]`.

## Cómo agregar un test

1. Si es una unidad nueva, creá `test/<unidad>_test.pl`; se autodescubre.
2. Importá `library(plunit)` y `test_support.pl`.
3. Definí los helpers antes de `begin_tests`, con prefijo propio.
4. Declará cada test con setup/cleanup del harness.

```prolog
:- use_module(library(plunit)).
:- use_module('test_support.pl').

mi_iniciar_licencia :-
    test_support:turno("quiero la licencia de conducir", _).

:- begin_tests(mi_unidad).

test(algo,
     [ setup(test_support:setup_harness),
       cleanup(test_support:teardown_harness)
     ]) :-
    mi_iniciar_licencia,
    test_support:fase_actual(confirmar_tramite),
    !.

:- end_tests(mi_unidad).
```

## Convenciones de los golden

`golden_test.pl` congela 7 conversaciones curadas a partir de trazas reales de
`logs/prolog.log`, reescritas y anonimizadas (no se copian teléfonos, DNI ni
CUIL, y no se hace replay de logs):

1. Licencia OK (`rules` + `hybrid`).
2. Libre deuda con varias opciones (`rules` + `hybrid`).
3. Cancelación (`rules` + `hybrid`).
4. Pausa + despedida + reanudación (`rules` + `hybrid`).
5. Ambigüedad sin LLM (`rules` + `hybrid`).
6. Texto libre con shortlist (`hybrid` con mock; variante `rules` sin LLM).
7. Turno médico con opciones (`rules` + `hybrid`).

Reglas:

- Asertá por **fase**, **estado persistido**, **exportación** y **substrings
  estables**; nunca por el texto exacto del LLM. La única igualdad textual
  permitida es la despedida canónica.
- Elegí candidatos **por nombre**, no por posición en la lista.
- Cada caso tiene tests separados `_rules` / `_hybrid` para que el fallo diga
  qué modo se rompió.
- Los flujos deterministas deben verificar `mock_llm_llamadas([])` también en
  `hybrid`; el único caso que consulta al LLM es el fallback de texto libre,
  que encola una respuesta `json(...)` con el esquema `busqueda`.
- Si un golden descubre un bug, se corrige en un commit aparte o se documenta
  como pendiente; no se ajusta la assertion para taparlo.

## Debug

- `turno_crudo/2` muestra la respuesta de error interno en vez de lanzar
  `dialogo_error_interno`.
- Para capturar `[METRICA]` en un test usá `library(streams)`:

  ```prolog
  :- use_module(library(streams), [with_output_to/3]).
  with_output_to(string(Salida),
                 observabilidad:log_evento(prueba, _{}),
                 [capture([user_output])])
  ```

  Las métricas van a `user_output`; nunca a `current_output` (en los workers
  HTTP ese stream es la respuesta al cliente y escribir ahí devuelve 500).
- `./chita.sh doctor` chequea binarios, `.env`, módulos Python, puertos y
  `library(plunit)`.
