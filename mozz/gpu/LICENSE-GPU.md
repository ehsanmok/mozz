# Licensing of the GPU path

This directory is part of `mozz` and is licensed under the MIT License,
the same as the rest of the project. See `LICENSE` at the repository
root. Nothing from Modular is copied into, bundled with, or
redistributed by this project.

**Using it requires `max-core`, which is governed by the
[MAX License](https://www.modular.com/legal/max-license). That is not an
open-source license.** Every other part of `mozz` builds against the Mojo
standard library alone; this directory imports `max.gpu` and
`max.gpu.host`, which ship in `max-core`.

That is why the GPU path is opt-in. Depending on `mozz` installs no MAX
component and compiles no file in this directory. Reaching it takes an
import from this package and a dependency you add yourself:

```mojo
from mozz.gpu import forall, fuzz
```

```toml
[dependencies]
mozz     = ">=0.3.0,<0.4"
max-core = "==26.8"   # GPU only, MAX License
```

`mozz` constrains the version of `max-core` without installing it, so a
version this code does not compile against is refused by the solver.

Read the MAX License before you add that line. It places conditions on
commercial and production use that the MIT license on this code does not,
and those conditions are between you and Modular.

"Mojo", "MAX" and "Modular" are used here only to name the software this
code depends on.

Nothing in this file is legal advice.
