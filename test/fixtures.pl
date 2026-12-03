:- module(fixtures, [
			      fixture_codigo/2,
			      fixture_tramite/4,
			      fixture_flujo/2
			  ]).

/** <module> Catalogo minimo para los tests.

Los hechos tienen la misma forma que los que carga tramite_json.pl desde las
APIs o desde los JSON de tramites/, pero viven solo en memoria durante el
test.  No se llaman APIs remotas ni se leen archivos.

Los codigos son enteros, igual que 'CodigoInterno' en los JSON locales y en
las APIs.  persistencia.pl declara tramite:integer para dato_tramite/5 y
tramite_en_espera/4, asi que usar atomos aca haria fallar assert_dato_tramite/5
con type_error(integer, ...).

El primer argumento de fixture_tramite/4 y fixture_flujo/2 es el codigo de
catalogo (el que usa tramite_codigo_nombre_descripcion_motor/4).  El dict
motor puede llevar otro 'codigochita', que es el que se manda al motor.

Claves importantes del dict motor:
  - codigochita: codigo que se envia al motor al completar el tramite
  - 'Automatizado': true para que la confirmacion pase por elegir_modo_tramite
  - 'Descripcion': instrucciones que muestra la fase de confirmacion
  - asincronico, loginNecesario: comportamiento del motor
  - entidad, categoria: metadata que usa nlu.pl para el matching
*/

%!  fixture_codigo(+Clave, -Codigo) is det.
%
%   Nombre legible -> codigo entero del tramite.  Los tests lo usan para no
%   repetir numeros magicos.
fixture_codigo(lic, 101).
fixture_codigo(turno_medico, 102).
fixture_codigo(libre_escobar, 103).
fixture_codigo(libre_pilar, 104).
fixture_codigo(cert_nacimiento, 105).

fixture_tramite(101, % lic
                "licencia de conducir",
                "Licencia de conducir",
                _{codigochita: 101,
                  'Automatizado': true,
                  'Descripcion': "Requisitos: DNI y domicilio en el municipio.",
                  asincronico: true,
                  loginNecesario: 0,
                  entidad: "Escobar",
                  categoria: "licencia"}).

fixture_tramite(102, % turno_medico
                "turno medico",
                "Turno medico",
                _{codigochita: 102,
                  'Automatizado': true,
                  'Descripcion': "Turno para atención médica en el centro de salud.",
                  asincronico: true,
                  loginNecesario: 0,
                  entidad: "Escobar",
                  categoria: "turno"}).

fixture_tramite(103, % libre_escobar
                "libre deuda municipio de escobar",
                "Libre deuda municipio de Escobar",
                _{codigochita: 103,
                  'Automatizado': false,
                  'Descripcion': "Certificado de libre deuda municipal.",
                  asincronico: false,
                  loginNecesario: 0,
                  entidad: "Escobar",
                  categoria: "libre_deuda"}).

fixture_tramite(104, % libre_pilar
                "libre deuda municipio de pilar",
                "Libre deuda municipio de Pilar",
                _{codigochita: 104,
                  'Automatizado': false,
                  'Descripcion': "Certificado de libre deuda municipal.",
                  asincronico: false,
                  loginNecesario: 0,
                  entidad: "Pilar",
                  categoria: "libre_deuda"}).

fixture_tramite(105, % cert_nacimiento
                "certificado de nacimiento",
                "Certificado de nacimiento",
                _{codigochita: 105,
                  'Automatizado': false,
                  'Descripcion': "Certificado de nacimiento.",
                  asincronico: false,
                  loginNecesario: 0,
                  entidad: "",
                  categoria: "certificado"}).

fixture_flujo(101, [
    paso('1', "dni", "¿Cuál es tu DNI?", "numero", []),
    paso('2', "fecha_nacimiento", "¿Cuál es tu fecha de nacimiento? (DD/MM/AAAA)", "fecha", [])
]).

fixture_flujo(102, [
    paso('1', "mayor", "¿Sos mayor de edad?", "booleano", []),
    paso('2', "tipo", "¿Qué tipo de turno necesitás?", "texto",
         [opcion("G", "General"), opcion("E", "Especialista")])
]).

fixture_flujo(103, []).
fixture_flujo(104, []).
fixture_flujo(105, []).
