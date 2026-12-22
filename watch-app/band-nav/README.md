## Quick start

### 1. Develop

```
npm install
npm run start
```

### 2. Build

```
npm run build
npm run release
```

### 4. Code style setup
Code style tooling validates and formats code, and checks commit messages, before `git commit`.

Prerequisite: the project must already be a git repository.

macOS or Linux
```
sh husky.sh
```

Windows
```
./husky.sh
```


## Learn more

See the [official documentation](https://iot.mi.com/vela/quickapp) to get familiar with quick apps.

## Language

The navigation page is English by default and has a Vietnamese table; both live in `src/common/strings.js` (`LANG_DEFAULT`, `setLang`, `strings()`).
The iPhone picks the language with `cfg.lang` (`"en"` | `"vi"`, see `docs/nav-protocol.md`). Add a string to both tables and read it in the page as `this.L.<key>` (template: `{{ L.<key> }}`).
Do not use `font-weight: bold` (no accented letters in the band's bold font). The debug page is English only.
