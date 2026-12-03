:- module(persistencia, [
			    init_db/0,
			    init_db/1,
			    detach_db/0,

			    % estado activo (una sola sesión activa por usuario) estado(user_id, fase, contexto, pasos)
			    estado/4,
			    assert_estado/4,
			    retract_estado/4,
			    retractall_estado/4,

			    % trámites pausados / pendientes tramite_pendiente(user_id, tramite_id, contexto, pasos contexto(tramite)
			    tramite_pendiente/4,
			    assert_tramite_pendiente/4,
			    retract_tramite_pendiente/4,
			    retractall_tramite_pendiente/4,

			    % tramite_en_espera(user_id, tramite, tramite_id, contexto) contexto(tramite,topic,tramiteid,auth_required)
			    tramite_en_espera/4, 
			    assert_tramite_en_espera/4,
			    retract_tramite_en_espera/4,
			    retractall_tramite_en_espera/4,

			    dato_tramite/5,
			    assert_dato_tramite/5,
			    retract_dato_tramite/5,
			    retractall_dato_tramite/5,

			    usuario_identificado/3,
			    assert_usuario_identificado/3,
			    retract_usuario_identificado/3,

			    % mapeo credentialID (verificacion Sovra) -> usuario pendiente
			    identificacion_pendiente/2,
			    assert_identificacion_pendiente/2,
			    retract_identificacion_pendiente/2
			]).

:- use_module(library(persistency)).


% --------------------------------------------------
% PERSISTENT FACTS
% --------------------------------------------------

:- persistent
       estado(
	   user_id:string,
	   fase:atom,
	   contexto:dict,
	   pasos:list
       ),

       tramite_pendiente(
	   user_id:string,
	   tramite_id:atom, 
	   contexto:dict,
	   pasos:list
       ),

       tramite_en_espera(
	   user_id:string,
	   tramite:integer, % (deberia ser el codigo)
	   tramite_id:atom,
	   contexto:dict
       ),

       dato_tramite(
	   user_id:string,
	   tramite:integer, % (deberia ser el codigo)
	   tramite_id: atom,
	   clave:atom,
	   valor:string
       ),

       usuario_identificado(
	   user_id:string,
	   token:string,
	   fecha_expiracion:string
       ),

       identificacion_pendiente(
	   credential_id:string,
	   user_id:string
       ).

% --------------------------------------------------
% INIT
% --------------------------------------------------

%!  init_db is det.
%
%   Adjunta la base persistente por defecto.  La ruta se puede cambiar con
%   CHITA_DB (pensado para tests); en produccion sigue siendo chatbot.db.
init_db :-
    db_file(Archivo),
    init_db(Archivo).

%!  init_db(+Archivo) is det.
%
%   Variante explicita para tests: adjunta Archivo como base persistente del
%   modulo persistencia.
init_db(Archivo) :-
    db_attach(Archivo, []),
    db_sync(gc).

%!  detach_db is det.
%
%   Desadjunta la base persistente y borra los hechos persistentes cargados en
%   memoria.  Es la contraparte de init_db/1 para el teardown de los tests.
detach_db :-
    catch(db_detach, _, true).

db_file(Archivo) :-
    (   getenv('CHITA_DB', Valor),
        Valor \== ''
    ->  Archivo = Valor
    ;   Archivo = 'chatbot.db'
    ).


