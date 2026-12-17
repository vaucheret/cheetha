# Chita Chatbot de Trámites — AGENTS.md

## Qué es este proyecto

Agente conversacional en español (protocolo A2A) que guía a los usuarios por trámites administrativos argentinos. Núcleo en SWI-Prolog, integración con WhatsApp vía Flask + Meta Cloud API, backend asíncrono con Kafka.

## Arquitectura

```
WhatsApp → Flask proxy (8070) → Prolog /chat (8000) → Kafka bridge (8090) → Kafka → Motor (simulado/real)
         ← Flask /enviar_mensaje ← Prolog /notificacion_tramite ← Kafka bridge ← Kafka ←
```

Alternativa: `flask_cloud_api_proxy_a2a.py` (8071), el mismo proxy pero actuando como **cliente A2A** del bridge (ver «Proxy WhatsApp vía A2A»).

- **chatbot.pl** — servidor HTTP, motor de diálogo (3 fases: buscar/confirmar/ejecutar), integración LLM (compatible OpenAI)
- **tramite_json.pl** — carga definiciones de trámites desde `tramites/*.json` locales y dos APIs remotas (RIL + GPS con auth por token)
- **persistencia.pl** — hechos persistentes en SQLite (`estado`, `tramite_pendiente`, `tramite_en_espera`, `dato_tramite`, `usuario_identificado`)
- **gramatica.pl** — parsers DCG para números (incl. spelling en español), fechas, booleanos
- **nlu.pl** — capa de decisión determinista: modo `CHITA_NLU_MODE`, actos de diálogo, matching de trámites (typos/alias/abreviaturas) y shortlist para el fallback del LLM
- **observabilidad.pl** — contadores en memoria, logs JSON `[METRICA]` por decisión/evento y snapshot para `GET /metricas`
- **flask_cloud_api_proxy.py** — webhook de WhatsApp Cloud API, transcripción de audios entrantes (`gpt-transcribe`), envío de PDF, enlaces DIDComm de identidad
- **flask_cloud_api_proxy_a2a.py** — igual que el anterior pero como cliente A2A del bridge (puerto 8071, proceso `flask_a2a`). **Es el proxy en uso**; el directo se mantiene como backup
- **kafka_bridge.py** — puentea Kafka `tramitesAsincronicos` → Prolog `/notificacion_tramite`
- **sistema_motor.py** / **motor_simulado.py** — procesadores backend simulados
- **chita_a2a_server.py** — bridge A2A (puerto 8001): expone a Chita como subagente vía protocolo A2A (JSON-RPC 2.0). Otros agentes (municipios) lo usan sin pasar por WhatsApp; también lo usa el proxy WhatsApp vía A2A
- **test_a2a_client.py** — cliente A2A de ejemplo (agente municipio ficticio)

## Arquitectura A2A (subagente)

```
                           ┌─ Bridge A2A (8001) ── /a2a (JSON-RPC)
Agentes municipio ── A2A ──┤   /.well-known/agent.json
(Google ADK, LangGraph…)   │   message/send → POST /chat_a2a (Prolog 8000)
                           │   tasks/get    → store in-memory del bridge
                           │   /internal/update_task ← Prolog (Kafka/DIDComm)
                           │        └─ push del Task → callback registrado
                           │           por el cliente (pushNotificationConfig)
                           │
WhatsApp ── Flask (8070) ──┤   POST /chat (8000, sin cambios)
WhatsApp ── Flask A2A (8071) ─┤   message/send → /a2a del bridge; push → /a2a/push
                           │
Kafka ── bridge (8090) ─→ Prolog /notificacion_tramite
   Prolog bifurca por Contexto.canal:
     whatsapp → POST FLASKURL/enviar_mensaje (como hoy)
     a2a      → POST 8001/internal/update_task
```

## Orden de inicio

### Forma recomendada: `chita.sh`

```bash
./chita.sh doctor             # preflight: binarios, .env, módulos Python, puertos
./chita.sh start              # levanta los 5 procesos, esperando readiness de cada uno
./chita.sh status             # tabla: proceso / PID / puerto / estado / uptime
./chita.sh restart prolog     # reinicia solo un proceso (ej. si falló el chatbot)
./chita.sh logs flask         # tail -f del log de un proceso (sin argumento: todos)
./chita.sh stop               # detiene todo en orden inverso
```

- PID files en `run/`, logs (con banner por arranque) en `logs/` (gitignored).
- Config por entorno: `CHITA_PROVIDER` (default `openai`), `PROLOG_PORT` (default `8000`), `PROLOG_READY_TIMEOUT` (default 90s), `PY_READY_TIMEOUT` (default 25s), `STOP_GRACE` (default 10s).
- Procesos: `prolog` (8000) → `a2a` (8001) → `kafka` (8090) → `flask` (8070) → `flask_a2a` (8071).
- `flask` y `flask_a2a` son alternativos: el webhook de WhatsApp (ngrok) apunta a uno solo; el otro queda en pie para pruebas. `FLASKURL` debe apuntar al proxy activo (Sovra registra el callback de identificación contra esa URL).
- El PID guardado para `prolog` es el del swipl real (dueño del puerto), no el del wrapper bash de flatpak (`~/.local/bin/swipl` → `flatpak run`), para que TERM/estado operen sobre el proceso correcto.

### Arranque manual (equivalente)

```bash
# 1. Chatbot Prolog (puerto 8000)
# OJO: '-t halt' a secas NO sirve: http_server/2 devuelve el control y el
# toplevel mata los threads al instante. Hace falta un goal bloqueante:
swipl -g "start_server(openai,8000)" -g "thread_get_message(_)" -t halt chatbot.pl
# o en REPL interactivo: start_server(openai,8000).

# 2. Bridge A2A (puerto 8001) — para que otros agentes usen a Chita como subagente
python3 chita_a2a_server.py

# 3. Kafka bridge (puerto 8090)
python3 kafka_bridge.py

# 4. (opcional) Motor simulado
python3 sistema_motor.py

# 5. Proxy Flask de WhatsApp (puerto 8070, habla directo con Prolog)
python3 flask_cloud_api_proxy.py
#    ...o su alternativa como cliente A2A (puerto 8071)
python3 flask_cloud_api_proxy_a2a.py

# 6. ngrok (exponer puerto 8070 o 8071 para WhatsApp, o 8001 para A2A)
ngrok http http://localhost:8070

# 7. Token de verificación del webhook de Meta (desde .env META_VERIFY_TOKEN):
#    mitokendeverificacion1739
```

## Variables `.env` requeridas

```
META_VERIFY_TOKEN=...
META_ACCESS_TOKEN=...
META_PHONE_NUMBER_ID=...
APP_ID=...
APP_SECRET=...
SHORT_TOKEN=...
PROLOG_BASE_URL=http://localhost:8000
KAFKA_BRIDGE_URL=http://localhost:8090
FLASKURL=https://<ngrok>.ngrok-free.app
# Opcional (A2A): si se setea, Prolog la usa para /internal/update_task
A2A_BRIDGE_URL=http://localhost:8001
# Opcional (NLU): hybrid = reglas + LLM de respaldo (default),
# llm = LLM siempre, rules = solo reglas sin llamadas al LLM
CHITA_NLU_MODE=hybrid
# Opcional: en hybrid, usar el LLM para redactar preguntas de datos (default 0 = deterministas)
CHITA_PREGUNTAS_LLM=0
# Opcional (robustez): máximo de mensajes de historial por usuario (default 20)
CHITA_HIST_MAX=20
# Opcional (LLM): timeout en segundos, reintentos, backoff en ms, fallas para abrir
# el circuit breaker por proveedor, cooldown en segundos y max_tokens del request
CHITA_LLM_TIMEOUT=15
CHITA_LLM_RETRIES=1
CHITA_LLM_BACKOFF_MS=500
CHITA_LLM_FAILS=3
CHITA_LLM_COOLDOWN=60
CHITA_LLM_MAX_TOKENS=300
# Opcional (observabilidad): habilita GET /metricas (default apagado)
CHITA_METRICAS=1
# Opcional (proxy vía A2A): puerto de flask_cloud_api_proxy_a2a.py y URL que registra
# como callback de push en el bridge para los resultados asíncronos
A2A_FLASK_PORT=8071
A2A_PUSH_CALLBACK_URL=http://localhost:8071/a2a/push
# Opcional (Sovra): token Bearer y URL de PedirVerificacion para la identificación (si no, defaults en chatbot.pl)
SOVRA_TOKEN=...
SOVRA_PEDIR_VERIFICACION_URL=https://thinknetc3.ddns.net/chitaV2/APISovraV2/api/Sovra/PedirVerificacion
# Opcional: URLs de las APIs de trámites (si no se setean, se usan los defaults hardcodeados)
RIL_TRAMITES_URL=https://thinknetc3.ddns.net/chitaV2/APIRIL/api/TramitesRIL/ListarTramitesSimulados
GPS_TRAMITES_URL=https://thinknetc3.ddns.net/chitav2/apigps/api/Tramite/ListarConParametros?Ticket=qwqw
GPS_TOKEN_URL=https://thinknetc3.ddns.net/chitaV2/APIGPS/api/Login/ObtenerToken?Usuario=fcuello&Clave=fc1234%21
# Opcional: Kafka — broker y tópicos (chatbot.pl, kafka_bridge.py y motores simulados)
KAFKA_BROKER=66.70.179.213:9092
KAFKA_TOPICO_ENVIO=tramitesPrueba
KAFKA_TOPICO_RESPUESTA=tramitesAsincronicos
```

Dependencias Python (no hay requirements.txt): `flask`, `kafka-python`, `requests`, `python-dotenv`, `openai`, `phonenumbers`

## Proveedores LLM (chatbot.pl, `provider_data/4`)

```prolog
set_provider(openai).      % gpt-6-luna (alternativa: gpt-6.1-terra)
set_provider(deepseek).    % deepseek/deepseek-v4.1-flash (via OpenRouter)
set_provider(gemini).      % google/gemma-4-31b-it:free (OpenRouter; es Gemma, no Gemini)
set_provider(groq).        % openai/gpt-oss-20b
set_provider(ollamalocal). % gemma4:latest (localhost:11434)
set_provider(gpt4all).     % Meta-Llama-3-8B-Instruct.Q4_0.gguf (localhost:4891)
```

- `gpt-5-mini` se retiró el 2026-12-11. `gpt-6-luna` es el más barato/rápido;
  `gpt-6.1-terra` es el reemplazo oficial (mejor calidad, ~10x más caro).
- Los `:free` de OpenRouter cambian seguido: si un proveedor falla con 404,
  verificar el ID vigente en `GET https://openrouter.ai/api/v1/models`.
- `anthropic` no está configurado: su Messages API usa otro formato de request
  y autenticación (`x-api-key` + `/v1/messages`), incompatible con `call_llm/3`.
  Si se necesita, hay que escribir un adaptador propio.

## NLU y máquina de estados del diálogo (chatbot.pl + nlu.pl)

3 fases: `buscar_tramite` → `confirmar_tramite` → `ejecutar_tramite`
- Las transiciones de fase se gestionan con `assert_estado/4` / `retract_estado/4` (persistentes en SQLite `chatbot.db`)

### Modos de NLU (`CHITA_NLU_MODE`)

| Modo | Búsqueda | Confirmación / control | Preguntas de datos |
|------|----------|------------------------|--------------------|
| `hybrid` (default) | reglas; LLM sólo si no hay match | reglas; LLM sólo si no hay acto | deterministas (`CHITA_PREGUNTAS_LLM=1` para LLM) |
| `llm` | LLM siempre (catálogo completo, historial recortado) | reglas; LLM como respaldo | LLM con caché |
| `rules` | sólo reglas, sin LLM | sólo reglas | deterministas |

- `nlu.pl` resuelve actos de diálogo completos (`despedida`, `saludo`, `ayuda`, `afirmacion`, `negacion`, `pausa`, `cancelacion`, `reanudacion`, `ambiguo`) reutilizando `gramatica.pl`.
- `candidatos_tramite/2` hace matching contra el catálogo vivo con normalización, alias (`manejar`→`conducir`), fuzzy por Levenshtein y penalización de `duplicado`/`renovación`.
- El fallback híbrido manda al LLM sólo una shortlist (top 8) y los últimos 8 mensajes del historial.
- Las confirmaciones y el control durante la ejecución usan `acto_dialogo/2`; el LLM sólo se consulta en `hybrid`/`llm` cuando la regla no reconoció la frase completa.
- Pausa, cancelación y despedida conservan el progreso como `tramite_pendiente` (con `tramiteid` y pasos restantes); «continuar»/«retomar» lo reanuda. «No» en `confirmar_continuar_tramite` también conserva el pendiente.
- Resultados de intención del LLM: `iniciar_nuevo`, `retomar_pendiente`, `preguntar`, `confirmar_si`, `confirmar_no`, `continuar`, `pausar_tramite`, `cancelar_tramite`
- Las respuestas libres del LLM pasan por `sanitizar_respuesta_llm/2` (sin JSON, fences ni URLs, ≤400 caracteres); si no pasan, se usa la plantilla determinista.
- Las clasificaciones del LLM pasan por `llm_json(+Historia,+Esquema,-Resultado)` (esquemas `busqueda`, `confirmacion`, `control`): valida claves/enums y devuelve `ok(Dict)|error(Motivo)` sin lanzar; un JSON inválido cae a la plantilla determinista.
- Reintentos sólo ante timeout/429/5xx con backoff exponencial; circuit breaker por proveedor (`CHITA_LLM_FAILS` fallas dentro de `CHITA_LLM_COOLDOWN`). El control LLM mapea `pausar_tramite`/`cancelar_tramite`/`despedida` a los mismos átomos que las reglas.
- Los turnos de un mismo usuario se serializan con un pool fijo de 64 mutexes (`con_usuario/2`); el historial se recorta a `CHITA_HIST_MAX` (default 20). Una exportación fallida conserva `tramite_en_espera` con `export_fallido:true`; payloads incompletos del motor degradan a texto/artifact nulo.

### Observabilidad (fase 2.3)

- `observabilidad.pl` emite una línea JSON por decisión en `user_output` (nunca `current_output`: en los workers HTTP ese stream es la respuesta al cliente y escribir ahí devuelve 500), por ejemplo:
  `[METRICA] {"accion":"iniciar_nuevo","evento":"decision","fase":"buscar_tramite","fuente":"dcg","ts":"..."}`
- Fuentes de decisión: `dcg|llm|fallback` (búsqueda, confirmación, control) y `cache|llm|plantilla` (preguntas). Las llamadas al LLM emiten `evento:"llamada_llm"` con `categoria` `ok|timeout|http_4xx|http_5xx|json_invalido|circuito_abierto`.
- Contadores: `turnos`, `llm_llamadas`, `llm_fallos`, `llm_reintentos`, `llm_circuito_abierto`, `nlu_dcg`, `nlu_llm`, `nlu_fallback`, `cache_hit`, `cache_miss`, `preguntas_plantilla`, `errores_fase`.
- `GET /metricas` devuelve el snapshot JSON sólo con `CHITA_METRICAS=1` (sin la variable responde 404). No se loguean UserID ni texto del usuario.
- En vivo: `./chita.sh logs prolog | grep METRICA`.

## Endpoints principales (chatbot.pl)

| Path | Método | Propósito |
|------|--------|-----------|
| `/chat` | POST | Diálogo principal WhatsApp (input: `{message:{user_id, text}}`, output: `{respuesta}`) |
| `/chat_a2a` | POST | Diálogo vía A2A (input: `{message:{user_id,text}, task_id, context_id}`, output: `{respuesta, estado, artifact?}`) |
| `/notificacion_tramite` | POST | Resultado asíncrono desde el puente Kafka |
| `/identificacion_usuario` | POST | Callback de verificación de identidad DIDComm |
| `/metricas` | GET | Snapshot de métricas (opt-in con `CHITA_METRICAS=1`; 404 si está apagado) |
| `/.well-known/agent.json` | GET | Agent card (legacy, protocolo custom) |

## Bridge A2A (chita_a2a_server.py, puerto 8001)

| Path | Método | Propósito |
|------|--------|-----------|
| `/.well-known/agent.json` | GET | Agent Card estándar A2A v0.2.6 |
| `/a2a` | POST | Despachador JSON-RPC 2.0 (`message/send`, `tasks/get`) |
| `/web` | GET | Interfaz web de testing (chat multi-turno desde el browser) |
| `/internal/update_task` | POST | Interno: Prolog notifica resultados asíncronos (Kafka/DIDComm) al bridge |

Push notifications: `message/send` acepta `params.pushNotificationConfig.url` (o `params.configuration.pushNotificationConfig.url`, o `message.metadata.callbackUrl`). El bridge guarda `{task_id: url}` y, cuando Prolog empuja un resultado a `/internal/update_task`, reenvía el Task actualizado a ese callback en un thread (para no bloquear el timeout de 5s de Prolog). En memoria: los clientes re-registran el callback en cada `message/send`.

Mapeo TaskState A2A ↔ fase Chita:
- `buscar/confirmar/ejecutar_tramite` pidiendo dato → `input-required`
- `tramite_completado` → export Kafka → `working`
- `handle_notificacion` Accion=4 (resultado) → `completed` + Artifact
- `solicitar_identificacion` (Sovra OID4VP) → `auth-required` + Artifact QR: el chatbot guarda `deep_link_verificacion` (URI `openid4vp://` ref) en el contexto de `tramite_en_espera`; `handle_chat_a2a` lo devuelve como Artifact y el bridge lo convierte a PNG data-URI (lib `qrcode`) para que `/web` lo muestre escaneable
- `terminar` / cancelar → `canceled`

El canal de salida (`enviar_resultado/5` en chatbot.pl) bifurca por `Contexto.canal`:
- `whatsapp` (default) → POST `FLASKURL/enviar_mensaje` (como hoy, retrocompatible)
- `a2a` → POST `A2A_BRIDGE_URL/internal/update_task`

## Proxy WhatsApp vía A2A (flask_cloud_api_proxy_a2a.py, puerto 8071)

Misma lógica de WhatsApp que el proxy directo (webhook, transcripción de audios entrantes, PDF, CTA de identificación, `/identificar`, `/identificacion_usuario`), pero actúa como **cliente A2A puro** del bridge, igual que cualquier agente externo:

- Turno del usuario → `message/send` (JSON-RPC 2.0) al bridge con `pushNotificationConfig.url` apuntando a su `A2A_PUSH_CALLBACK_URL` (`/a2a/push`).
- Respuesta síncrona: texto de `task.status.message` → WhatsApp (PDF si hay link, CTA si contiene `/identificar?`).
- Resultados asíncronos: Prolog → `/internal/update_task` → el bridge pushea el Task → `/a2a/push` entrega a WhatsApp sólo los mensajes agent nuevos del `history` (índice `delivered_hist` por sesión, evita duplicar la respuesta síncrona).
- Sesión en memoria: `sender_wa → {context_id, task_id, delivered_hist}` + `task_id → sender_wa`; un `context_id` estable por número de WhatsApp.
- No expone `/enviar_mensaje` (con `canal:a2a` el Prolog no lo usa).
- Env vars: `A2A_FLASK_PORT` (default 8071), `A2A_PUSH_CALLBACK_URL` (default `http://localhost:8071/a2a/push`).

**Riesgo conocido (revisar más adelante):** tanto el mapeo de sesiones del proxy como los callbacks de push y los tasks del bridge viven sólo en memoria. Si se reinicia el bridge o el proxy se pierden los tasks/callbacks activos: los resultados asíncronos en vuelo (Kafka/DIDComm) no llegan a WhatsApp hasta el próximo `message/send` del usuario (que re-registra el callback y recrea el task con el mismo id). Antes de producción: persistir el mapeo (SQLite) y/o re-registro de callbacks, y evaluar persistencia de tasks en el bridge.

## Carga de trámites

Tres fuentes se cargan al inicio (en orden):
1. API RIL remota → `tramite_codigo_nombre_descripcion_motor/4`
2. API GPS remota (con bearer token de `thinknetc3.ddns.net`) → actualiza existentes + agrega `flujo_tramite_codigo_pasos/2`
3. `tramites/*.json` locales → agrega trámites estáticos con `automatizado:false`

Los trámites de GPS cuyo `codigoRIL` no matchea nada de RIL se ignoran con un "Aviso:" en el log (antes, uno solo de estos desincronizados hacía fallar `start_server` completo y el servidor no arrancaba).

## Persistencia

SQLite vía `library(persistency)`, archivo: `chatbot.db`. Hechos: `estado/4`, `tramite_pendiente/4`, `tramite_en_espera/4`, `dato_tramite/5`, `usuario_identificado/3`.

## Tests (offline)

Suite PLUnit que corre sin red ni servicios levantados y no toca `chatbot.db`, `pregunta_cache.pl` ni `logs/`:

```bash
./chita.sh test               # toda la suite
./chita.sh test golden        # solo una unidad
./chita.sh doctor             # verifica binarios y library(plunit)
```

También directo: `swipl -q -f none test/run_tests.pl [unidad]`.

| Unidad | Qué cubre |
|---|---|
| `gramatica` | números, fechas, booleanos, opciones, actos DCG |
| `nlu` | actos de diálogo, matching, alias/fuzzy, shortlist, modos |
| `fsm` | flujo completo, pausa/continuación, cancelación, despedida, mapeo A2A |
| `cache` | archivo corrupto, versionado, escritura atómica |
| `harness` | smoke del aislamiento (DB, caché, catálogo, LLM, Kafka) |
| `llm` | `llm_json/3`, esquemas, reintentos, circuit breaker, request |
| `concurrencia` | mutex por usuario, historial acotado, export tolerante, validadores HTTP |
| `observabilidad` | contadores, `[METRICA]`, `con_tiempo/2`, instrumentación |
| `golden` | 7 conversaciones curadas y anonimizadas, en `rules` y `hybrid` |

Layout de `test/`:

- `run_tests.pl`: autodescubre `test/*_test.pl` y corre una unidad o todas.
- `test_support.pl`: harness (`setup_harness/0` / `teardown_harness/0`), driver `turno/2,3` y `turno_crudo/2,3`, mocks y hooks.
- `fixtures.pl`: catálogo mínimo en memoria (`101` licencia, `102` turno médico, `103`/`104` libre deuda Escobar/Pilar, `105` certificado de nacimiento) y flujos.
- `<unidad>_test.pl`: tests PLUnit; todos se cargan en el módulo `user`, así que los helpers locales van prefijados para no colisionar.

Aislamiento y seams:

- `setup_harness/0` guarda y restaura env vars, crea un directorio temporal por test y apunta `CHITA_DB`/`CHITA_CACHE_FILE` ahí, reemplaza el catálogo por fixtures, cambia el proveedor a `mock`, reinicia circuit breaker y observabilidad, y limpia colas. Fuerza `CHITA_NLU_MODE=rules` y `CHITA_PREGUNTAS_LLM=0`; un test `hybrid` debe hacer `setenv('CHITA_NLU_MODE', 'hybrid')` después del setup.
- LLM: cola FIFO con `mock_llm_encolar/1` (`texto/1`, `json/1`, `choices/1`, `http/2`, `timeout`, `error/1`) a través de `chatbot:llm_transporte_hook/4`; `mock_llm_llamadas/1` verifica llamadas (en `rules` y flujos deterministas de `hybrid` debe ser `[]`).
- Exportación: `chatbot:exportar_tramite_hook/5` captura la exportación sin Kafka (`exportaciones/1`, `exportacion_fallida/0`).
- Concurrencia: `chatbot:dialogo_test_hook/1` ejecuta un goal encolado dentro del mutex del usuario.
- Golden: assertions por fase/estado/substring (nunca texto exacto del LLM, salvo la despedida canónica); candidatos elegidos por nombre, no por orden; un test por modo. Los casos salen de `logs/prolog.log` pero reescritos y anonimizados, sin PII ni replay.

Detalle del harness, formularios de mock, cómo agregar fixtures/tests, convenciones golden y debug: ver `test/README.md`.

## Advertencias

- No hay archivos de gestor de paquetes (no `requirements.txt`, no `package.json`). Instalar dependencias Python manualmente.
- Prolog requiere SWI-Prolog con `library(persistency)` (incluida) y `library(http)`.
- La caché de preguntas persiste en `pregunta_cache.pl` al completar un trámite.
- `.env` está en `.gitignore`; nunca commitear secretos.
- `estado_usuarios.pl` está gitignorado (archivo de estado en runtime).
- Git remote: `https://github.com/vaucheret/cheetha.git`
- Tests PLUnit offline en `test/` (`./chita.sh test [unidad]`): `gramatica`, `nlu`, `fsm`, `cache`, `harness`, `llm`, `concurrencia`, `observabilidad`, `golden`. Usan DB/caché temporales y no tocan `chatbot.db`, `pregunta_cache.pl` ni `logs/`. Ver `test/README.md`. Los scripts `testurl.pl`/`test_url_asincronico.pl` siguen siendo pruebas manuales contra servicios levantados.
- Normalización de números de WhatsApp en `flask_cloud_api_proxy.py:105-116` — maneja prefijo argentino `549`.
- Respuestas por voz (TTS) **desactivadas**: se quitó `text_to_speech_and_send` de ambos proxies. El modelo `gpt-4o-mini-tts` vence el 2027-01-06 y su reemplazo (`gpt-realtime-2.1-mini`, WebSocket) implica cambiar de API, no solo el nombre del modelo. Para reactivar la voz hay que implementar el flujo Realtime en un módulo aparte (opciones y costos relevados en la sesión de migración). La transcripción de audios entrantes sí sigue activa con `gpt-transcribe` (vence el 2027-02-26; su sucesor es `gpt-live-transcribe`, solo streaming).
- **Adjuntos de trámites (`flask_cloud_api_proxy_a2a.py`).** Al completarse un trámite el motor manda URLs de certificados (`.../chita/PDFs/<hash>.pdf`, `.../chitaV2/Varios/QRs/<hash>.svg`). El proxy A2A los toma de `task.artifacts` —la misma fuente que `/web`— los descarga, los sube con la **Media Upload API** y los manda por `media_id`. No se construye ninguna URL pública: `request.host_url` en el push del bridge es `http://localhost:8071`, y Meta no puede descargar de ahí (el envío devolvía 202 pero el documento nunca llegaba). Dedup por `delivered_arts` en la sesión, ya que el bridge acumula artifacts en el mismo task. Los `.svg` se rasterizan a PNG porque WhatsApp sólo acepta `.jpeg/.png/.webp` como imagen y `.pdf/.doc(x)/.xls(x)/.ppt(x)/.txt` como documento.
- Rasterizar SVG requiere ImageMagick (`convert` o `magick`) o `inkscape` en el PATH; si no hay ninguno, el adjunto se saltea con un warning. Los temporales se borran después de subirlos.
- El proxy **directo** (backup) sigue con el comportamiento viejo: detecta el adjunto por regex del texto (`extraer_link_pdf`, exige `.pdf` literal) y arma el link con `request.host_url` (funciona porque se llama desde el webhook de ngrok o desde `FLASKURL`). No maneja `.svg`.
