# ACCESSOR-01 — Cobertura real de los cinco callsites de metadata

Fecha 2026-11-30. Base `ip2pwa@a67062e` + ISA-01. Artefacto
`ISyWebKit-unsigned.ipa`, sha256 `21d1d8a9…`.

## Catálogo (reproducible)

Los cinco `bl` a `swift_getSingletonMetadata` del artefacto, con la función que
los contiene:

| # | callsite | contenedor | tipo | descriptor | metadata (AP) | traduce | ejecuta |
|---|---|---|---|---:|---:|---|---|
| 1 | `0x10000671c` | `DiagnosticsViewVMa` | struct | `0x100041c8c` | `0x51518` | sí | **sí** |
| 2 | `0x100014ab8` | `AppModelCMa` | **class** | `0x100041da8` | — | sí | **no** (clase) |
| 3 | `0x10001ce58` | `ContainerStateVMaTm` | struct | `0x100041e6c` | `0x51e38` | sí | **sí** |
| 4 | `0x1000267ec` | `ProviderSnapshotVMaTm` | struct | `0x100041f78` | `0x520b0` | sí | **sí** |
| 5 | `0x10003619c` | `TrackMetadataVMa` | struct | `0x100042388` | `0x53170` | sí | **sí** |

Todos los pares descriptor → AP salen de `ip2pwa meta` (recuperación estática
independiente de la ejecución).

## Ejecución observada

```
DiagnosticsViewVMa  x2=273548 (0x42c8c) -> x0=333080 (0x51518)  x1=0
ContainerStateVMaTm x2=274028 (0x42e6c) -> x0=335416 (0x51e38)  x1=0
ProviderSnapshotVMaTm x2=274296 (0x42f78) -> x0=336048 (0x520b0) x1=0
TrackMetadataVMa    x2=275336 (0x43388) -> x0=340336 (0x53170)  x1=0
```

Cada `x0` coincide con el address point recuperado del propio artefacto y
`x1 = 0` (State Complete).

**Aviso (META-05):** esa coincidencia es circular — ambos lados salen del mismo
símbolo `Mf`. Demuestra que la tabla y el accessor concuerdan, **no** que el
objeto sea metadata válida: para `ProviderSnapshot` el layout leído resultó
imposible (`docs/META-05-ORACLE-REPORT.md`).

## Cobertura, por dimensiones separadas

| dimensión | valor |
|---|---|
| callsites identificados | 5 / 5 |
| funciones contenedoras decodificables | 5 / 5 |
| traducibles a WASM | 5 / 5 |
| ejecutables (metadata devuelta) | **4 / 5** |
| con equivalencia independiente de layout | 0 / 5 (pendiente, ver ORACLE-01) |

## El quinto: AppModelCMa (clase)

`AppModel` es una **clase**, no un struct. Su metadata no sigue el layout de
struct:

```
AppModelVMf @0x100050af8:
  +0:  0x0000000000000000        kind = 0 (Class)
  +8:  0x00100001000149c4        puntero a __text (no al descriptor)
  +16: 0x8010000000000040        flags
  +24: 0x0010000100050a68
```

`metadata[1]` **no** es el descriptor (`AppModelCMn = 0x100041da8`), y la
búsqueda de address point (que exige `[1] == descriptor`) no encuentra par, así
que el stub no lo cubre y ejecutar produce `RuntimeError: unreachable`.

Conclusión: el bloqueo de AppModel **no** es de decodificación (ya traduce) sino
de **layout de metadata de clase**. No se simula: se declara como pendiente.
Implementarlo exige el layout de `ClassMetadata` (descriptor, superclase, vtable)
y, probablemente, inicialización en dos fases.

## Limitaciones

- El accessor devuelve el objeto de metadata; no se ha ejecutado todavía una
  función que *opere* con él (ver G10).
- `ProviderSnapshot`, `ContainerState` y `TrackMetadata` son structs vacíos
  (size 0). `DiagnosticsView` también (size 0). La cobertura es de tipos sin
  layout, no de structs con campos.
- La validación es de coherencia interna (mismo artefacto); falta el oráculo
  independiente de layout.

---

## Corrección tras META-05 (misma fecha)

Lo anterior medía «el accessor devuelve `x0`/`x1`», no «la metadata es válida».

Con el bit `Incomplete` ya identificado (`MetadataValues.h:167`), el estado real
de los cinco callsites es:

| # | contenedor | traduce | llega a la metadata | metadata utilizable |
|---|---|---|---|---|
| 1 | `DiagnosticsViewVMa` | sí | sí | **no** (Incomplete) |
| 2 | `AppModelCMa` | sí | no (clase) | no |
| 3 | `ContainerStateVMaTm` | sí | sí | **no** (Incomplete) |
| 4 | `ProviderSnapshotVMaTm` | sí | sí | **no** (Incomplete) |
| 5 | `TrackMetadataVMa` | sí | sí | **no** (Incomplete) |

Y aparte, `ContentViewVMa` —que no es uno de los cinco porque no llama al
runtime— sí devuelve metadata **completa** (`flags=0x00010007`, size 16,
stride 16) por el camino rápido.

Cobertura correcta:

| dimensión | valor |
|---|---|
| callsites que llaman al runtime, traducidos | 5/5 |
| con metadata devuelta y cabecera válida | 4/5 |
| con metadata **completa** (State=Complete legítimo) | **0/5** |
| accessor por camino rápido con metadata completa | 1 (`ContentView`) |

El «4/5 ejecutados» anterior era por tanto **optimista**: los valores se
devolvían, pero declararlos Complete los inventaba. Ahora esos 4 fallan de forma
segura y el único caso completo es `ContentView`.
