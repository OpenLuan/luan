# Third-Party Licenses

Luan includes the following third-party browser assets in `web/_admin/` and
`web/_agent/`. Their licenses apply to those assets and are separate from the
MIT license for Luan itself.

## marked

- Version: 15.0.12
- Files: `marked.min.js`
- License: MIT
- Upstream: https://github.com/markedjs/marked
- Copyright: Christopher Jeffrey and contributors

The bundled file contains its upstream copyright and license notice.

## KaTeX

- Version: 0.16.22
- Files: `katex.min.js`, `katex.min.css`
- License: MIT
- Upstream: https://github.com/KaTeX/KaTeX

The bundled KaTeX JavaScript and CSS are distributed under the KaTeX MIT
license.

## KaTeX fonts

- Files: `web/_admin/fonts/*.woff2` and `web/_agent/fonts/*.woff2`
- License: SIL Open Font License 1.1
- Upstream: https://github.com/KaTeX/KaTeX/tree/main/fonts

The KaTeX font files are distributed under the SIL Open Font License 1.1.
The license text is available at:
https://scripts.sil.org/OFL

## License scope

This file records the licenses for third-party assets currently bundled in this
repository. Other dependencies used by the build image or by the host system
retain their own licenses and are not relicensed by Luan's MIT license.
