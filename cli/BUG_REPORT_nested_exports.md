# CLI: scan crashes on package.json with nested conditional `exports`

## Summary

Running the Omlet CLI against a package whose `package.json` uses **modern
nested conditional `exports`** (where an export condition such as `import` maps
to a further object like `{ "types": ..., "default": ... }`) crashes with a
`TypeError` instead of resolving the entry point. This is a common shape emitted
by current bundlers (tsup, tshy, etc.), so many up-to-date packages trigger it.

## Steps to reproduce

1. Create a package whose `package.json` contains nested conditional exports,
   e.g.:

   ```json
   {
     "name": "project",
     "exports": {
       ".": {
         "import": {
           "types": "./dist/main.d.ts",
           "default": "./dist/main.js"
         }
       }
     }
   }
   ```

2. Run the CLI against it:

   ```sh
   omlet analyze
   ```

   (Equivalently, this is reproduced by the added test case
   `should extract the main entry point from the \`exports\`
   (object)(object)(object)(object) field` in
   `cli/node-src/projectUtils/projectUtils.test.ts`.)

## Observed behavior

The scan aborts with a `TypeError` — the nested condition object is passed to
the path-normalization helper where a string is expected:

```
TypeError: The "path" argument must be of type string. Received an instance of Object
    at Object.normalize (node_modules/upath/build/code/upath.js:51:33)
    at normalizeTrimPath (node-src/fileUtils.ts:46:58)
    at rewritePath (node-src/projectUtils/projectUtils.ts:397:67)
        at Array.map (<anonymous>)
    at findPackageMainEntryPoints (node-src/projectUtils/projectUtils.ts:444:44)
    at ProjectSetupResolver.readExportMap (node-src/projectUtils/projectUtils.ts:472:39)
    at ProjectSetupResolver.readPackages (node-src/projectUtils/projectUtils.ts:559:49)
    at ProjectSetupResolver.create (node-src/projectUtils/projectUtils.ts:82:9)
```

## Expected behavior

The CLI should follow the nested conditional-exports object down to its
resolvable ES-module string (the `default` / `import` leaf) and use that as the
package entry point, so the scan completes successfully — the same way it
already handles a condition that maps directly to a string.

## Root cause

In `cli/node-src/projectUtils/projectUtils.ts`, `getExportPaths()` assumes every
export condition maps to a **string**:

```ts
const conditionalExports = Object.entries(exportsValue)
    .filter((entry): entry is [string, string] => {
        const [condition] = entry;
        return isEsModuleCondition(condition);
    })
    .map(([, path]) => path);
```

When a condition (e.g. `"import"`) maps to a nested object, that object survives
the filter and is returned as a "path". It is then handed to `rewritePath` →
`normalizeTrimPath` (`cli/node-src/fileUtils.ts`) → `upath.normalize(<object>)`,
which throws.

The type definition reflects the same wrong assumption in
`cli/node-src/projectUtils/packageJson.ts`:

```ts
type ExportsObject = {
    [K in ExportCondition]?: string; // nested condition objects are not allowed
};
```

A fix would recurse into nested condition objects in `getExportPaths` and widen
`ExportsObject` to allow a condition to map to either a string, an array, or a
nested conditions object.

## Environment

- **Component:** CLI
- **Node.js:** v24.16.0
- **OS:** macOS (Darwin 25.5.0)
- **Omlet CLI:** `@omlet/cli@1.0.0`
