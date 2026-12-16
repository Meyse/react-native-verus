import { Disklet, justFiles, navigateDisklet } from 'disklet'

// Valu: extra VRSC checkpoints, newer than the ones in the pinned Swift SDK. They are checked
// against lightwalletd and added by `scripts/verus-checkpoints.py`. No extra VRSCTEST checkpoints:
// VRSCTEST wallets start at the Sapling activation.
export const checkpointDirs = ['checkpoints/vrsc']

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
