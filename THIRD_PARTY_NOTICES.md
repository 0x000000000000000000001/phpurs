# Third-party notices

`phpurs` embeds or links the following open-source components in its source
distribution, bundled Node.js host (`bin/phpurs.js`), and prebuilt native
compiler binaries (`phpurs-<version>-<target>`).

## purescript-backend-optimizer

- **License:** MIT
- **Upstream:** <https://github.com/aristanetworks/purescript-backend-optimizer>
- **Pinned fork:** <https://github.com/0x000000000000000000001/purescript-backend-optimizer>

```text
Copyright (c) 2022 Arista Networks, Inc.

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## Go standard library runtime (embedded in native binaries)

- **License:** BSD-3-Clause
- **Upstream:** <https://go.dev>

```text
Copyright 2009 The Go Authors.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are
met:

   * Redistributions of source code must retain the above copyright
notice, this list of conditions and the following disclaimer.
   * Redistributions in binary form must reproduce the above
copyright notice, this list of conditions and the following disclaimer
in the documentation and/or other materials provided with the
distribution.
   * Neither the name of Google LLC nor the names of its
contributors may be used to endorse or promote products derived from
this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
"AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
DEALINGS IN THE SOFTWARE.
```

## github.com/dlclark/regexp2 (embedded in native binaries)

- **License:** MIT
- **Upstream:** <https://github.com/dlclark/regexp2>

```text
Copyright (c) 2015 Doug Clark

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## PureScript compiler & core library packages

- **PureScript compiler (used to build the JavaScript compiler host):** BSD-3-Clause.
  Copyright (c) 2013-2017 Phil Freeman, (c) 2014-2017 Gary Burgess, and
  contributors (<https://github.com/purescript/purescript>).
- **Core PureScript packages** (`prelude`, `arrays`, `bifunctors`, `console`,
  `control`, `effect`, `aff`, `either`, `exceptions`, `foldable-traversable`,
  `foreign`, `foreign-object`, `integers`, `lists`, `maybe`, `newtype`,
  `node-*`, `numbers`, `ordered-collections`, `partial`, `refs`, `strings`,
  `tailrec`, `transformers`, `tuples`, `unfoldable`, `unsafe-coerce`, etc.):
  MIT / BSD-3-Clause / Apache-2.0 (see `spago.lock` for exact versions and
  upstream repositories).
