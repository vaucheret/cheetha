:- module(observabilidad, [
    log_decision/4,
    log_evento/2,
    log_error/2,
    inc_contador/1,
    inc_contador/2,
    metricas/1,
    reiniciar/0,
    con_tiempo/2,
    habilitadas/0
]).

/** <module> Observabilidad del dialogo de Chita.

Una linea JSON por evento con prefijo `[METRICA]` en user_output, de modo
que `./chita.sh logs prolog | grep METRICA` muestre decisiones parseables.

Nunca escribir a current_output: en los threads worker del servidor HTTP,
current_output es el stream de respuesta al cliente y cualquier escritura
ahi corrompe la respuesta (SWI responde 500 "Illegal HTTP parameter").

Reglas de diseno:
  - No se registran datos personales (UserID, texto del usuario, credenciales).
    El llamador pasa fase/fuente/accion y, si hace falta, un dict con
    metadata tecnica (latencia, proveedor, codigo de estado).
  - Los contadores viven en memoria del proceso; se reinician al arrancar.
  - `GET /metricas` esta apagado por defecto (CHITA_METRICAS=1 lo habilita):
    el webhook de WhatsApp suele estar expuesto por ngrok.
*/

:- use_module(library(apply), [foldl/4]).
:- use_module(library(lists), [append/3]).
:- use_module(library(json), [atom_json_dict/3]).

:- dynamic contador/2.

:- meta_predicate con_tiempo(0, -).

%!  contadores_conocidos(-Lista) is det.
%
%   Claves que el snapshot siempre incluye, aunque valgan 0.
contadores_conocidos([
    turnos,
    llm_llamadas,
    llm_fallos,
    llm_reintentos,
    llm_circuito_abierto,
    nlu_dcg,
    nlu_llm,
    nlu_fallback,
    cache_hit,
    cache_miss,
    preguntas_plantilla,
    errores_fase
]).

%!  habilitadas is semidet.
%
%   CHITA_METRICAS=1 habilita GET /metricas.  Default apagado.
habilitadas :-
    getenv('CHITA_METRICAS', Valor),
    Valor == '1'.

%!  reiniciar is det.
reiniciar :-
    retractall(contador(_, _)).

%!  inc_contador(+Clave) is det.
%!  inc_contador(+Clave, +Delta) is det.
inc_contador(Clave) :-
    inc_contador(Clave, 1).

inc_contador(Clave, Delta) :-
    with_mutex(observabilidad_contadores, inc_contador_lock(Clave, Delta)).

inc_contador_lock(Clave, Delta) :-
    (   retract(contador(Clave, V0))
    ->  V is V0 + Delta
    ;   V = Delta
    ),
    assertz(contador(Clave, V)).

%!  metricas(-Snapshot) is det.
%
%   Snapshot plano: ts + todas las claves conocidas + las que se hayan
%   incrementado fuera del catalogo.
metricas(Snapshot) :-
    get_time(Now),
    format_time(string(Ts), '%FT%T%z', Now),
    contadores_conocidos(Conocidos),
    findall(Clave, contador(Clave, _), Dinamicas),
    append(Conocidos, Dinamicas, Todas0),
    sort(Todas0, Todas),
    foldl(contador_a_dict, Todas, _{ts:Ts}, Snapshot).

contador_a_dict(Clave, Dict0, Dict) :-
    valor_contador(Clave, Valor),
    put_dict(Clave, Dict0, Valor, Dict).

valor_contador(Clave, Valor) :-
    (   contador(Clave, V)
    ->  Valor = V
    ;   Valor = 0
    ).

%!  log_decision(+Fase, +Fuente, +Accion, +Extra) is det.
%
%   Extra es un dict con metadata adicional (p. ej. _{latencia_ms:3}).
log_decision(Fase, Fuente, Accion, Extra) :-
    log_metrica(_{evento:"decision", fase:Fase, fuente:Fuente, accion:Accion},
                Extra).

%!  log_evento(+Evento, +Extra) is det.
log_evento(Evento, Extra) :-
    log_metrica(_{evento:Evento}, Extra).

%!  log_error(+Contexto, +Error) is det.
%
%   Contexto es un atomo o termino tecnico.  No incluir UserID ni texto del
%   usuario: el log de decisiones debe quedar libre de PII.
log_error(Contexto, Error) :-
    termino_a_texto(Contexto, ContextoTexto),
    termino_a_texto(Error, ErrorTexto),
    recortar(ErrorTexto, 500, ErrorCorto),
    log_metrica(_{evento:"error",
                  contexto:ContextoTexto,
                  error:ErrorCorto}, _{}).

%!  con_tiempo(:Goal, -Milisegundos) is semidet.
%
%   Ejecuta Goal y unifica Milisegundos con la duracion en ms.  Si Goal
%   falla, con_tiempo falla.  Las excepciones se propagan.
con_tiempo(Goal, Ms) :-
    get_time(T0),
    call(Goal),
    get_time(T1),
    Ms is round((T1 - T0) * 1000).

% ——————————————————————————————————————
% Interno
% ——————————————————————————————————————

log_metrica(Base, Extra) :-
    get_time(Now),
    format_time(string(Ts), '%FT%T%z', Now),
    put_dict(_{ts:Ts}, Base, ConTs),
    (   is_dict(Extra)
    ->  put_dict(Extra, ConTs, Dict)
    ;   Dict = ConTs
    ),
    escribir_metrica(Dict).

escribir_metrica(Dict) :-
    catch(atom_json_dict(Atom, Dict, [width(0)]), _,
          Atom = '{"evento":"metrica_invalida"}'),
    % user_output, NO current_output: en los workers HTTP current_output es
    % el stream de la respuesta y escribir ahi produce un 500.
    format(user_output, "[METRICA] ~s~n", [Atom]).

termino_a_texto(Termino, Texto) :-
    (   string(Termino)
    ->  Texto = Termino
    ;   atom(Termino)
    ->  atom_string(Termino, Texto)
    ;   catch(format(string(Texto), "~w", [Termino]), _, Texto = "termino")
    ).

recortar(Texto, Max, Recortado) :-
    string_length(Texto, Largo),
    (   Largo =< Max
    ->  Recortado = Texto
    ;   sub_string(Texto, 0, Max, _, Recortado)
    ).
