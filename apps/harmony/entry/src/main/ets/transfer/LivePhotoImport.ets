import { zlib } from '@kit.BasicServicesKit';
import { fileIo, statfs } from '@kit.CoreFileKit';
import { checkLivePhotoExtractSize } from '../queue/LivePhotoBundleZip';
import { validateLivePhotoBundleEntries } from './TransferInbox';
import type { LivePhotoBundleParts } from './TransferInbox';

export async function unpackLivePhotoBundle(
  zipPath: string, zipName: string, directory: string
): Promise<LivePhotoBundleParts> {
  checkLivePhotoExtractSize(await zlib.getOriginalSize(zipPath), await statfs.getFreeSize(directory));
  await zlib.decompressFile(zipPath, directory, {});
  const entries: Array<string> = fileIo.listFileSync(directory, { recursion: true })
    .map((entry: string): string => entry.replace(/^\/+/, ''));
  return validateLivePhotoBundleEntries(zipName, entries);
}
