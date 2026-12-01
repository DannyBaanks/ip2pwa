# META-06 — Completitud de metadata: qué se puede y qué no

Fecha 2026-11-30. Base `ip2pwa@f3aeb67` (rama `exp/abi-recovery`, limpio).
Artefacto `ISyWebKit-unsigned.ipa` sha256 `21d1d8a9…`.

Este informe corrige la premisa con la que cerró el turno anterior — *«el field
descriptor da 7 campos y sus tipos; de ahí deben derivarse los offsets»* — y
cierra el bloqueo con una ruta que no inventa nada.

## 1. La premisa era falsa: el field descriptor no lleva offsets

Verificado en el artefacto. La ABI real de `FieldDescriptor` es
`{relName, relSuper, uint16 Kind, uint16 RecordSize, uint32 NumFields}`, y cada
`FieldRecord` es **sólo** `{Flags, MangledTypeName, FieldName}`.

`TrackMetadata`, `fielddesc=0x1000469d4`, `NumFields=7`, `RecordSize=12`:

| campo | tipo manglado |
|---|---|
| `id` | `SSSg` |
| `title` | `SSSg` |
| `artist` | `SSSg` |
| `album` | `SSSg` |
| `artworkURL` | `\x02\xe3\|` (URL?) |
| `canonicalURL` | `\x02\xe3\|` (URL?) |
| `durationMS` | `SiSg` |

Nombres e identidad de tipo: **cero offsets, cero align, cero padding**. Ese
dato no existe en el artefacto porque su sitio natural es el runtime.

## 2. El runtime que completa la metadata no está en la imagen

Los cuatro tipos con `Incomplete` declaran `initKind=1` en su descriptor, es
decir `TargetSingletonMetadataInitialization` (`ABI_Metadata.h:4049`). Su
`CompletionFunction` es un GOT slot en `__DATA_CONST` que vale **0x0** en el
archivo:

| tipo | slot del completer | valor en archivo |
|---|---|---:|
| `TrackMetadata` | `0x100052150` | 0x0 |
| `ProviderSnapshot` | `0x100051090` | 0x0 |
| `DiagnosticsView` | `0x1000504f0` | 0x0 |

El compilador delegó la completitud a `libswiftCore`/`libswift_Concurrency`.
`swift_getSingletonMetadata` es justamente el hook que invoca ese completer.

**Conclusión:** completar la metadata **no** es factible leyendo el artefacto.
Hay que ejecutar código que vive fuera de él.

## 3. Pero el artefacto sí contiene el oráculo que faltaba

El inventario `ip2pwa meta` da 44 pares descriptor→address point: **40 completos**
y 4 incompletos. Entre los completos hay tipos con campos no triviales, y sus
`size`/`stride` son layout **Darwin arm64 real**, no una réplica Linux:

| tipo | campos | size | stride | flags |
|---|---|---:|---:|---|
| `ProviderCapabilities` | 7× `Bool` | 7 | 7 | `0x0` |
| `PlaybackProbe` | 2× `Bool` | 2 | 2 | `0x0` |
| `PlaybackSnapshot` | `String` + enum + `Int?` | 33 | 40 | `0x2030007` |
| `BrowserConfiguration` | enum + `String` + 6×`Bool` + `Int` | 43 | 48 | `0x2030007` |
| `PageMetadata` | 5×`String?` + `Double?` + `String?` + `Double?` + `[String]?` | 136 | 136 | `0x2030007` |

Estos cinco son testigos independientes del artefacto, no del oráculo Linux.

## 4. Modelo derivado y calibrado

Con `String=16`, `String?=16`, `URL?=16`, `Int=8`, `Int?=9`, `Bool=1`,
`Double?=9` y alineación 8 (la `IsNonPOD` de los flags exige alignMask 7):

```
BrowserConfiguration  = pad(enum,8)+String16+3Bool+pad+Int8+3Bool   = 43   observado 43   OK
PlaybackSnapshot      = String16+enum1+pad+Int?9                    = 33   observado 33   OK
PageMetadata          = 5x16+9+pad+16+9+pad+8                       = 136  observado 136  OK
ProviderCapabilities  = 7xBool                                      = 7    observado 7    OK
PlaybackProbe         = 2xBool                                      = 2    observado 2    OK
```

Cinco de cinco. El modelo **no se ajustó para encajar**: los cinco testigos se
eligieron por estar completos, antes de calcular nada.

Aplicado a los tipos incompletos:

```
TrackMetadata    = 4×String?(64) + 2×URL?(32) + Int?(9) = 105, stride 112
ProviderSnapshot = String16 + String16 + TrackMetadata105(→144) + Playback33 + Caps7 = 184, stride 184
  offsets: track@32  playback@144  capabilities@177
```

## 5. Corrección al oráculo ORACLE-01

`TrackMetadataLikeness = 105/112` **acierta**, pero por composición accidental:
sus siete campos son `Optional` y el empaquetado de spare bits da el mismo
número en Linux y en Darwin para este caso.

`ProviderSnapshotLikeness = 171/176` **está mal para el tipo real**. La réplica
usaba `PlaybackLikeness` (3×`Int` = 24) y `CapabilitiesLikeness` (3×`Bool` = 3),
cuando los tipos reales son `PlaybackSnapshot` (33) y `ProviderCapabilities` (7).
El valor correcto es **184/184**.

Es decir: el oráculo Linux no era el problema principal, pero su segunda fila
nunca describió al tipo real.

## 6. Estado de los gates

| gate | antes | ahora |
|---|---|---|
| META-05 | DEMONSTRATED (causa raíz `Incomplete`) | sin cambios |
| META-06 | — | **DEMONSTRATED** (bloqueo caracterizado: el completer no está en la imagen) |
| layout de tipo con campos | NOT_DEMONSTRATED | **INFERRED** — ver §7 |
| ORACLE-01 | DEMONSTRATED | DEMONSTRATED, con la corrección de §5 |

## 7. Qué queda demostrado y con qué etiqueta

- **DEMONSTRATED**: los 4 tipos tienen `Incomplete`; su `CompletionFunction`
  vale 0 en el archivo; el field descriptor no contiene offsets; los 5 testigos
  completos tienen los `size`/`stride` de la tabla de §3.
- **INFERRED**: `TrackMetadata = 105/112` y `ProviderSnapshot = 184/184`, por
  modelo calibrado contra cinco testigos del propio artefacto.
- **NOT_DEMONSTRATED**: que el runtime, al completar, produzca exactamente esos
  valores. Para eso hace falta ejecutar el completer, que no está en la imagen
  — o el toolchain Apple que sigue bloqueado (TOOLCHAIN-01).

La etiqueta honesta para el layout es **INFERRED**, no `DEMONSTRATED`. Devolver
`State = Complete` sigue prohibido y el gate `tools/metadata_gate.sh` lo impone.

## 8. Falsación

El modelo cae si algún tipo completo de la imagen no cuadra con él. Cinco
cuadran. Un sexto testigo con un campo de tipo distinto (p. ej. `Array`,
`Dictionary`, `class`) lo pondría a prueba de verdad; el corpus tiene 40
completos, así que la prueba es ampliable sin salir del artefacto.

## 9. Reproducción

```bash
ip2pwa meta   <ipa>          # 44 pares, columna incomplete
ip2pwa types  <ipa>          # nombres por descriptor
```

El parseo de `FieldDescriptor` de §1 se hizo con un script de verificación
aparte; incorporarlo como `ip2pwa fields <ipa> --sym <tipo>` es el paso natural
si se quiere que el dato quede en el tool y no en este informe.
