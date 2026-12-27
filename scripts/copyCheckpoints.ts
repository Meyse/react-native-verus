import { Disklet, justFiles, navigateDisklet } from 'disklet'

// Valu: extra Verus checkpoints, newer than the ones in the pinned Swift SDK. They are checked
// against lightwalletd and added by `scripts/verus-checkpoints.py`.
export const checkpointDirs = ['checkpoints/vrsc', 'checkpoints/vrsctest']

/**
 * Copies the extra Verus checkpoints into the Swift SDK folders that the podspec bundles.
 */
export async function copyCheckpoints(disklet: Disklet): Promise<void> {
  console.log('Copying checkpoints...')
  for (const dir of checkpointDirs) {
    const fromDisklet = navigateDisklet(disklet, dir)
    const toDisklet = navigateDisklet(
      disklet,
      `ios/ZCashLightClientKit/Resources/${dir}`
    )
    const files = justFiles(await fromDisklet.list())
    for (const file of files) {
      if (!file.endsWith('.json')) continue
      await toDisklet.setText(file, await fromDisklet.getText(file))
    }
  }
}
