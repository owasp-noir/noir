export interface UploadFiles {
  assetData: unknown[];
  sidecarData: unknown[];
}

export interface UploadedFileInfo {
  buffer: unknown;
  mimetype: string;
  originalname: string;
}

export const FILE_UPLOAD_FIELD = 'proof';
