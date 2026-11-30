# Propuesta — Foreign Metadata, primer experimento

Fecha 2026-11-30. Basada en el catálogo `6686c726…` (1013 clausuras) generado
desde `ISyWebKit-unsigned.ipa` `21d1d8a9…`.

> Esto es una propuesta, no una implementación. Nada de lo que sigue está hecho.

## 1. Qué dice el catálogo

Reparto de bloqueos por clausura:

| bloqueos | clausuras |
|---:|---:|
| 0 (enlazable) | 728 |
| 1 | 139 |
| 2 | 60 |
| 3 | 80 |
| 4-6 | 6 |

Es decir: **139 clausuras están a un solo símbolo de ser enlazables**. Ese es el
yacimiento, y es donde conviene excavar primero.

Los bloqueos individuales que más clausuras desbloquean **por sí solos**:

| símbolo | desbloquea | aparece en |
|---|---:|---:|
| `_swift_getSingletonMetadata` | **33** | 39 |
| `_swift_getTypeByMangledNameInContext` | 18 | 68 |
| `_$ss6HasherV8_combineyySuF` (Hasher.combine) | 11 | 35 |
| `_$sSS4hash4intoys6HasherVz_tF` (String.hash) | 10 | 35 |
| `_swift_getOpaqueTypeConformance` | 5 | 5 |

Y los **tipos extranjeros**, que era mi candidato anterior:

| tipo | desbloquea solo | aparece en |
|---|---:|---:|
| `Foundation.URL` | **1** | 8 |
| `SwiftUI.DismissAction` | 0 | 6 |
| `Combine.Published` | 2 | 3 |

**Me equivoqué al proponer `Foundation.URL`.** Con los números del catálogo delante:
sólo 3 clausuras de todo el binario tienen un tipo extranjero como único bloqueo
(`Combine.Published` ×2, `Foundation.URL` ×1).
Incorporar metadata de Foundation no desbloquearía prácticamente nada, y además
arrastra licencias de redistribución.

Lo que bloquea de verdad es **el runtime del propio lenguaje**.

## 2. Criterios (§17) aplicados

Puntuación 1 (malo) – 3 (bueno).

| criterio | `getSingletonMetadata` | `getTypeByMangledNameInContext` | `Hasher` | `Foundation.URL` |
|---|---:|---:|---:|---:|
| clausuras desbloqueadas en solitario | **3** (33) | 2 (18) | 2 (21) | 1 (1) |
| complejidad semántica (3 = simple) | 2 | 1 | 1 | 1 |
| dependencias transitivas (3 = ninguna) | 2 | 1 | 1 | 1 |
| referencia verificable | **3** | 2 | 2 | 2 |
| ABI determinada | 2 | 2 | 1 | 1 |
| licencias | **3** (Apache-2.0 + runtime exception) | 3 | 3 | 1 (propietario) |
| riesgo de regresión | 2 | 2 | 1 | 1 |
| utilidad para ISyWebKit | 3 | 3 | 2 | 2 |

## 3. Recomendación

**Primer experimento: `_swift_getSingletonMetadata`, como identidad bajo una
premisa falsable.**

La premisa, comprobada en disco (no asumida): **este binario no tiene sección
`__swift5_type_metadata`**. Sin registros de completado, el runtime no tiene nada
que completar; el accessor del tipo ya hace:

```
mov  x8, x0          ; guarda Metadata*
ldr  x0, [x1]        ; mira la caché del descriptor
cbz  x0, slow        ; si está vacía, llama al runtime
ret                  ; si no, devuelve la caché
slow:  bl _swift_getSingletonMetadata
```

Si el runtime devuelve `x0` sin cambios (identidad), las 33 clausuras toman el
camino rápido y dejan de necesitarlo. La propuesta **no** es "implementar
`swift_getSingletonMetadata`": es comprobar si, en este artefacto, es una
identidad, y retirarla del catálogo de bloqueos sólo si la evidencia lo sostiene.

### Por qué no los otros (todavía)

- **`getTypeByMangledNameInContext`** (18): ya sabemos por medición que el nombre
  no llega como literal; exige el decodificador de `__swift5_typeref`. Es el
  segundo experimento natural, no el primero.
- **`Hasher`** (21 entre sus dos símbolos): la firma es simple, pero el **layout
  de `Hasher` no es ABI pública**. Si el layout difiere, los mixes divergen en
  silencio — exactamente el tipo de fallo que este proyecto prohíbe. Antes habría
  que demostrar el layout; por eso va tercero.
- **`Foundation.URL`**: 1 clausura, licencia propietaria, y no desbloquea nada
  por sí misma.

## 4. Diseño del experimento

### Alcance

1. Marcar `_swift_getSingletonMetadata` como shim de identidad **condicionado**:
   sólo si el artefacto no declara `__swift5_type_metadata`. Si la sección
   existe, el shim no se aplica y la clausura sigue bloqueada (fail closed).
2. Re-generar el catálogo y ver cuántas de las 33 pasan a `LINKABLE`.
3. Ejecutar esas clausuras en intérprete y en wasm y comparar.

### Verificación (lo que la hace diferencial y no circular)

1. **Igualdad de dos caminos dentro del mismo binario**: para cada tipo de los 50
   declarados, el accessor `<T>VMa` del artefacto y nuestra resolución deben
   devolver el mismo `Metadata*`. Son dos implementaciones independientes que ya
   viven en el IPA; no hace falta dispositivo.
2. **Intérprete vs wasm** para cada clausura desbloqueada: mismo valor, mismo
   estado final de memoria en los registros leídos.
3. **No regresión**: los gates actuales (`gate.sh` con 6 corpus, `isywebkit_gate.sh`
   con los dos sondeos) siguen verdes; las 728 enlazables siguen siéndolo.

### Criterios de aceptación

- Las 33 clausuras pasan a `LINKABLE` y **ninguna** queda con comportamiento
  distinto entre intérprete y wasm.
- El conteo de `LINKABLE` sube exactamente en las que sólo dependían de ese
  símbolo, ni una más (una subida mayor significaría que el shim está tapando
  algo).
- Los dos caminos de metadata coinciden en los 50 tipos.

### Criterios de fallo (parar y reportar)

- Aparece cualquier `__swift5_type_metadata` con contenido → la premisa es falsa.
- Alguna clausura difiere entre motores.
- El número de enlazables sube más de lo previsto.
- Cualquier clausura previamente verde se rompe.

En cualquiera de esos casos: se revierte el shim, se conservan los números y se
documenta como `DIVERGENT`.

### Fuera de alcance

- Implementar `swift_getSingletonMetadata` de forma general.
- Metadata de tipos genéricos.
- Cualquier framework de Apple.

## 5. Licencias y cumplimiento

- Swift runtime: Apache-2.0 con *runtime exception*. Reimplementar su
  comportamiento es viable; no se redistribuye código de Apple.
- Foundation/SwiftUI/Combine: **no se tocan** en esta fase. Si más adelante se
  usaran artefactos del SDK local, serían para verificación local y no se
  incorporarían al PWA distribuible sin comprobar condiciones.

## 6. Riesgos

| riesgo | mitigación |
|---|---|
| Identidad incorrecta enmascara una inicialización real | fail-closed por sección ausente + doble camino de metadata |
| Subida de `LINKABLE` por clasificación laxa | se compara el conjunto exacto, no el conteo |
| Regresión silenciosa en las 728 | gates completos antes de aceptar |
| Conclusión sobre un binario y generalización indebida | la propuesta es por artefacto; el shim se aplica condicionado a la sección |

## 7. Rollback

- `git revert` del commit del shim y del cambio en `contracts`/clasificación.
- El catálogo se regenera; los artefactos wasm de las dos invocables no cambian.
- ISyMusic no requiere cambios: sólo vería más entradas `ENLAZABLE`.

## 8. Qué seguiría sin demostrarse

Aunque el experimento salga bien:

- Que esas clausuras sean **semánticamente equivalentes** a iOS: no hay
  referencia nativa para un símbolo de app. Seguiría siendo `NOT_DEMONSTRATED`.
- `getTypeByMangledNameInContext` (18), `Hasher` (21) y todo Combine/SwiftUI.
- Compatibilidad WebKit/iPhone y traducción de aplicaciones completas.

## 9. Estimación

Un turno de trabajo: shim condicionado, regeneración del catálogo, doble camino de
metadata para los 50 tipos, gates y reporte. Si la premisa falla, se sabe en la
primera media hora y se para.

---

## 10. Ejecutado (2026-11-30) — premisa FALSADA

### Lo que se hizo

1. La premisa se comprobó en código: `swiftmeta.hasTypeMetadataRecords()` sobre
   el artefacto. Resultado: **no hay `__swift5_type_metadata`**. Cierto.
2. `_swift_getSingletonMetadata` se marcó como identidad condicionada
   (`program_builder.identityFor`) y se regeneró el catálogo.

### Lo que midió

```
sin shim:  728 linkable   catálogo 6686c726…
con shim:  761 linkable   catálogo 7d205d46…
```

Diferencia de conjuntos: **+33 exactas**, 0 perdidas, y las 33 tenían
`_swift_getSingletonMetadata` como único bloqueo previo. El criterio de conteo
se cumplió al carácter.

### Por qué se rechaza igualmente

Al ejecutar la primera del lote
(`_$s9ISyWebKit0B9ContainerV0bD5StateVWOc`) el intérprete revienta:

```
100004aa4: mov x0, #0x0
100004aa8: bl  ...StateVMa          ; accessor con x0 = 0
100004ab0: ldur x8, [x0, #-8]       ; metadata->kind  <- x0 era 0
```

El accessor pasa `x0 = 0` y el shim devuelve ese mismo 0. La función desreferencia
el resultado, así que **la identidad no puede ser correcta**: hace falta
*calcular* la metadata, no limitarse a devolver el argumento.

Esto activa el criterio de fallo del §4: se revierte.

### Estado tras revertir

- El shim queda **opt-in**: `--singleton-identity` (y sólo si el artefacto no
  declara registros de completado).
- Catálogo por defecto: **728 linkable, sha `6686c726…`** — byte-idéntico al de
  antes del experimento, lo que además confirma que el catálogo es determinista.
- Clasificación del resultado: **DIVERGENT**.

### Corrección del ABI (leída del runtime público, no deducida)

`include/swift/Runtime/Metadata.h` declara:

```c
SWIFT_RUNTIME_EXPORT SWIFT_CC(swift)
MetadataResponse swift_getSingletonMetadata(MetadataRequest request,
                                            const TypeContextDescriptor *description);
```

Es decir: entra `(MetadataRequest, descriptor)` y sale un **`MetadataResponse`
de dos palabras** `{ Metadata *Value; const ValueWitnessTable *State; }` (x0 y
x1). No es `(Metadata*, descriptor) -> Metadata*`.

Mi shim de identidad no era sólo optimista: era **inválido en ABI**. Devolvía el
`request` como si fuera metadata y **nunca escribía x1 (la VWT)**. Eso explica el
`ldur x8,[x0,#-8]` con x0 basura mejor que cualquier teoría semántica.

Y el layout que sí hay que respetar (`docs/ABI/TypeMetadata.rst`):

- VWT en `metadata[-1]`, kind en `metadata[0]`, descriptor en `metadata[1]`
  (struct/enum).
- `MetadataResponse.State` es la VWT; sin ella no hay tamaño ni layout.

### Qué enseña

El camino barato no existe. Para desbloquear esas 33 hay que **producir metadata
real** (registros de metadata / bounds del descriptor), no sustituir la llamada
por un no-op. Queda descartado con evidencia y no se vuelve a intentar por esa
vía.

Siguiente candidato sigue siendo `getTypeByMangledNameInContext` (18), que ya
tiene el despacho construido y sólo le falta el decodificador de `__swift5_typeref`.


## 11. Decodificador de `__swift5_typeref` (2026-11-30) — acotado, no resuelto

### Lo que sí está establecido

`include/swift/Basic/RelativePointer.h` define las reglas:

- Un puntero relativo es un **offset con signo de 32 bits desde la dirección del
  propio campo**.
- `RelativeIndirectablePointer`: **bit bajo = indirecto**. Si está puesto, el
  destino es una variable que contiene el puntero absoluto.
- `RelativeDirectPointerIntPair`: los bits bajos (`alignof(offset)-1`) guardan un
  entero pequeño; el resto es el offset.

Esto es la mitad del decodificador y está citable, no deducido.

### Lo que está falsado

Hipótesis "`__swift5_typeref` es un array plano de punteros relativos":

```
entradas=3192  directos=1681  indirectos=1511
resolubles=300  colgando=2892   (9.4 %)
```

Un formato correcto resolvería ~100 %. Se probaron además registros de 5 bytes
(`kind` + offset, desde el campo y desde +1) y dan 0.2 %. Las tres caen.

**La sección no es un array plano**: es un flujo con un byte de tipo por
referencia, y hay nombres comprimidos con sustituciones.

### Lo que falta

La definición exacta del flujo está en IRGen (`TypeRef`), no en las cabeceras
públicas. Los dos intentos de traerla dieron 404:

- `lib/IRGen/TypeRef.h`
- `include/swift/Runtime/RelativePointer.h` (la ruta buena es `Basic/`)

Sin ese fichero, derivar el formato por prueba y error es justo lo que el
proyecto prohíbe. **Siguiente acción concreta**: obtener `lib/IRGen/TypeRef.h` y
`lib/IRGen/GenType.cpp` de un checkout local de Swift (o del tarball de fuentes)
y validar el flujo contra estos mismos 3192 registros hasta ≥99 % de
resolubilidad. Sólo entonces tiene sentido tocar el resolver.

### Estado

- `ip2pwa typeref <ipa>` queda como **verificador de hipótesis**, con su salida
  etiquetada como tal; no se usa en producción.
- El resolver de tipos sigue sin dispararse (`mangled_sites=0`), como en §10.
