// Run this script as `node -r sucrase/register ./scripts/updateSources.ts`
//
// It will download third-party source code, modify it,
// and install it into the correct locations.

import { execFileSync } from 'child_process'
import { deepList, justFiles, makeNodeDisklet, navigateDisklet } from 'disklet'
import { existsSync, mkdirSync, readFileSync, rmSync, statSync, writeFileSync } from 'fs'
import { join } from 'path'

import { copyCheckpoints } from './copyCheckpoints'

const disklet = makeNodeDisklet(join(__dirname, '../'))
const tmp = join(__dirname, '../tmp')

async function main(): Promise<void> {
  if (!existsSync(tmp)) mkdirSync(tmp)
  await downloadSources()
  patchSwiftSdk()
  await rebuildXcframework()
  await copySwift()
  await copyCheckpoints(disklet)
}

function downloadSources(): void {
  getRepo(
    'ZcashLightClientKit',
    'https://github.com/VerusCoin/verus-swift-wallet-sdk.git',
    // 2.0.3:
    'f6d871b292555f849abbd7b5626fcbdc41be9333'
  )
  getRepo(
    'zcash-light-client-ffi',
    'https://github.com/VerusCoin/verus-lightclient-ffi.git',
    '8a1c24f4ff4fef1c73e87e79c44240210c5abe73'
  )
}

/**
 * Valu: applies our changes to the pinned Swift SDK (cheaper block cache, larger batches,
 * Verus checkpoint files with the `tree` key). `getRepo` checks out with `-f`, so the
 * patch always applies to a clean tree.
 */
function patchSwiftSdk(): void {
  console.log('Patching ZcashLightClientKit...')
  loudExec(join(tmp, 'ZCashLightClientKit'), [
    'git',
    'apply',
    '--whitespace=nowarn',
    // From scripts/ or from the compiled scripts-built/ copy:
    join(__dirname, '..', 'scripts', 'patches', 'verus-swift-wallet-sdk.patch')
  ])
}

/**
 * Valu: skips the long Rust rebuild only when the XCFramework on disk was built from the same
 * inputs and is complete. The stamp holds the FFI commit (it pins Cargo.lock, so every Rust
 * dependency), the Rust compiler version and the build recipe version below; the check also needs
 * both library slices and the generated header. Bump `ffiRecipeVersion` when `buildXcframework`
 * changes.
 */
const ffiStampFile = join(__dirname, '../ios/.ffi-stamp')
const ffiRecipeVersion = 2
const installedHeader = join(__dirname, '../ios/zcashlc.h')
const xcframeworkSlices = ['ios-arm64', 'ios-arm64_x86_64-simulator']

function ffiStamp(): string {
  const ffiCommit = execFileSync('git', ['rev-parse', 'HEAD'], {
    cwd: join(tmp, 'zcash-light-client-ffi'),
    encoding: 'utf8'
  }).trim()
  let rustc = 'unknown'
  try {
    rustc = execFileSync('rustc', ['--version'], { encoding: 'utf8' }).trim()
  } catch (error) {}
  return JSON.stringify({ ffiCommit, rustc, recipe: ffiRecipeVersion })
}

function hasCompleteXcframework(): boolean {
  const xcframework = join(__dirname, '../ios/libzcashlc.xcframework')
  for (const slice of xcframeworkSlices) {
    const library = join(xcframework, slice, 'libzcashlc.a')
    if (!existsSync(library) || statSync(library).size === 0) return false
  }
  return (
    existsSync(join(xcframework, 'Info.plist')) &&
    existsSync(installedHeader) &&
    readFileSync(installedHeader, 'utf8').includes('zcashlc_')
  )
}

let rustBuildSkipped = false
let pendingFfiStamp: string | undefined

async function rebuildXcframework(): Promise<void> {
  const stamp = ffiStamp()
  if (
    process.env.RNV_BUILD_RUST !== '1' &&
    hasCompleteXcframework() &&
    existsSync(ffiStampFile) &&
    readFileSync(ffiStampFile, 'utf8') === stamp
  ) {
    console.log(`XCFramework is up to date (${stamp}), skipping the Rust build.`)
    rustBuildSkipped = true
    return
  }
  rmSync(ffiStampFile, { force: true })
  await buildXcframework()
  // Written in copySwift, after the header is installed: an interrupted install leaves no stamp.
  pendingFfiStamp = stamp
}

async function buildXcframework(): Promise<void> {
  console.log('Creating XCFramework…')

  // Always start from a clean XCFramework
  await disklet.delete('ios/libzcashlc.xcframework')

  const vendorRoot = join(__dirname, '..', 'tmp', 'zcash-light-client-ffi')

  loudExec(tmp, [
    'bash',
    '-lc',
    `
      set -euo pipefail
      cd "${vendorRoot}"
      make clean
      make install
      make xcframework
    `
  ])

  await disklet.setData(
    'tmp/lib/ios-simulator/libzcashlc.a',
    await disklet.getData(
      'tmp/zcash-light-client-ffi/products/ios-simulator/universal/libzcashlc.a'
    )
  )
  await disklet.setData(
    'tmp/lib/ios/libzcashlc.a',
    await disklet.getData(
      'tmp/zcash-light-client-ffi/products/ios-device/universal/libzcashlc.a'
    )
  )

  loudExec(tmp, [
    'xcodebuild',
    '-create-xcframework',
    '-library',
    join(__dirname, '../tmp/lib/ios-simulator/libzcashlc.a'),
    '-library',
    join(__dirname, '../tmp/lib/ios/libzcashlc.a'),
    '-output',
    join(__dirname, '../ios/libzcashlc.xcframework')
  ])

  console.log('XCFramework created at ios/libzcashlc.xcframework')
}

/**
 * Copies swift code, with modifications.
 */
async function copySwift(): Promise<void> {
  console.log('Copying swift sources...')
  const fromDisklet = navigateDisklet(
    disklet,
    'tmp/ZCashLightClientKit/Sources'
  )
  const toDisklet = navigateDisklet(disklet, 'ios')
  await toDisklet.delete('ZCashLightClientKit/')
  const files = justFiles(await deepList(fromDisklet, 'ZCashLightClientKit/'))

  for (const file of files) {
    const text = await fromDisklet.getText(file)
    const fixed = text
      // We are lumping everything into one module,
      // so we don't need to import this externally:
      .replace('import libzcashlc', '')
      // The Swift package manager synthesizes a "Bundle.module" accessor,
      // but with CocoaPods we need to load things manually:
      .replace(
        'Bundle.module.bundleURL.appendingPathComponent("checkpoints/mainnet/")',
        // Valu: Verus checkpoints only. A Zcash checkpoint must never load for a Verus chain.
        'Bundle.main.url(forResource: "verus-vrsc", withExtension: "bundle")!'
      )
      .replace(
        'Bundle.module.bundleURL.appendingPathComponent("checkpoints/testnet/")',
        'Bundle.main.url(forResource: "verus-vrsctest", withExtension: "bundle")!'
      )
      // This block of code uses "Bundle.module" too,
      // but we can just delete it since phone builds don't need it:
      .replace(/static let macOS = BundleCheckpointURLProvider.*}\)/s, '')
      .replace(
        `public static func from(decimal: Decimal) -> Zatoshi`,
        `public static func from(decimal: Foundation.Decimal) -> Zatoshi`
      )

    await toDisklet.setText(file, fixed)
  }

  // Valu: when the Rust build was skipped, ios/zcashlc.h is the header that
  // `hasCompleteXcframework` checked; the Rust build folder may be gone.
  if (rustBuildSkipped) return

  // Copy the generated Rust header into the Swift location. `make xcframework`
  // copies it out of the Rust build without checking, so a missing or empty
  // header here means codegen produced nothing:
  const headerPath =
    'tmp/zcash-light-client-ffi/releases/XCFramework/libzcashlc.xcframework/ios-arm64/libzcashlc.framework/Headers/zcashlc.h'
  const header = await disklet.getText(headerPath).catch(() => '')
  if (!header.includes('zcashlc_')) {
    throw new Error(`cbindgen produced no usable header at ${headerPath}`)
  }
  await disklet.setText('ios/zcashlc.h', header)
  if (pendingFfiStamp != null) writeFileSync(ffiStampFile, pendingFfiStamp)
}

/**
 * Clones a git repo and checks our a hash.
 */
function getRepo(name: string, uri: string, hash: string): void {
  const path = join(tmp, name)

  // Either clone or fetch:
  if (!existsSync(path)) {
    console.log(`Cloning ${name}...`)
    loudExec(tmp, ['git', 'clone', uri, name])
  } else {
    // We might already have the right commit, so fetch lazily:
    try {
      loudExec(path, ['git', 'fetch'])
    } catch (error) {
      console.log(error)
    }
  }

  // Checkout:
  console.log(`Checking out ${name}...`)
  loudExec(path, ['git', 'checkout', '-f', hash])
}

/**
 * Runs a command and displays its results.
 */
function loudExec(path: string, argv: string[]): void {
  execFileSync(argv[0], argv.slice(1), {
    cwd: path,
    stdio: 'inherit',
    encoding: 'utf8'
  })
}

main().catch(error => {
  console.log(error)
  process.exit(1)
})
