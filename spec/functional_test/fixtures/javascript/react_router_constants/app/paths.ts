const ROOT = "catalog";
export const CONCERTS_BASE = "shows";
export const LABELS_BASE = `${ROOT}/labels`;
export const PATHS = { artists: "artists", artist: { edit: "edit" } } as const;
export const STAGE = "stages/:stageId";
export enum Section {
  Merch = "merch",
}
export { PRESS_BASE } from "./press-paths";
const BOX_OFFICE = "box-office";
export default BOX_OFFICE;
