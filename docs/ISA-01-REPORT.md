# ISA-01 — `LDR (literal)` y el desbloqueo de accessors

Fecha 2026-11-30. Base `ip2pwa@a67062e`. Artefacto `ISyWebKit-unsigned.ipa`,
sha256 `21d1d8a9…`.

## Diagnóstico (no supuesto)

`ip2pwa needs <ipa> --sym '$s9ISyWebKit8AppModelCMa'`:

```
ip2pwa: unsupported at 0x15a94 word=0x581dffe0 (Unsupported)
error: UnsupportedInstruction
```

Desensamblado del artefacto en `0x100014a94` (= guest `0x15a94`):

```
100014a8c:  mov  x8, x0            ; guarda el request
100014a90:  nop
100014a94:  ldr  x0, #0x3bffc      ; <-- LDR (literal)
100014a98:  cbz  x0, slow
100014a9c:  mov  x1, #0
100014aa0:  ret
```

Es la carga del *cache slot* del accessor desde el pool de literales. No es una
instrucción exótica: es la primera instrucción de la ruta rápida de **todos** los
accessors de singleton.

## Dónde fallaba

En el **decoder**. El intérprete y el lowering WASM ya sabían hacer `.ldr` con
dirección efectiva `rn + imm`; el encoding de literal (`0x18000000`) no se
decodificaba y caía al `Unsupported` final.

## Encoding (ARM ARM)

```
LDR (literal):  opc 011 0 00 imm19 Rt
  opc = 00 -> LDR  Wt   (zero-extend a 64)
  opc = 01 -> LDR  Xt
  opc = 10 -> LDRSW Xt  (sign-extend)
  opc = 11 -> PRFM      (no soportado: no es una carga)
  direccion = PC + sext(imm19:21 << 2)
```

Implementado en `src/a64.zig` (`decode`), con la dirección resuelta **una vez**
en decode y guardada en `Insn.target`; el intérprete (`memAddr`) y el emisor
WASM (`emitAddrOf`) la usan cuando `insn.lit` está puesto. No se añade una
instrucción nueva al IR ni se toca el modelo de registros.

## Alcance de la instrucción en el artefacto

`0x581dffe0` aparece **1 vez** con esa forma exacta (el accessor de AppModel),
pero la familia `ldr <reg>, #literal` aparece en cada accessor de singleton: es
la misma instrucción con otro `Rt`/`imm19`.

## Pruebas

`src/a64.zig` (unitarias, `zig build test`):

1. `0x581DFFE0` en `0x15a94` → `ldr x0`, `size=8`, `target=0x15a94+0x3bffc`.
2. `LDR Wt` → `size=4, ldopc=1`; `LDRSW` → `size=4, ldopc=2`.
3. Literal negativo (apunta hacia atrás) → `target = addr - 0x10`.
4. `PRFM` → `error.Unsupported` (reconocer no es soportar).

## Efecto

`AppModelCMa`, `DiagnosticsViewVMa` y `TrackMetadataVMa` dejan de fallar en
decode: los tres traducen (12–14 instrucciones, 1 externo:
`swift_getSingletonMetadata`).

## Limitaciones

- `PRFM` sigue sin soporte (correcto: no es una carga).
- La familia literal con `opc=11` no se interpreta como carga en ningún sitio.
- No se ha revisado todavía si quedan otras familias de instrucciones sin
  decodificar en rutas no ejercitadas.
