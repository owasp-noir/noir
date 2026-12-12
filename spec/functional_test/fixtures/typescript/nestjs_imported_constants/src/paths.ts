export const API_PREFIX = 'api';
export const PETS_PATH = 'pets';
export const ALIAS_PATH = 'alias';
export const METHOD_ROUTE = 'by-const';
export const BASE = 'tpl';
export const TYPED: string = 'typed';
export const ASCONST = 'asconst' as const;
export const OBJ_PATH = 'objform';
// Computed at runtime: never read as a literal.
export const FN_PATH = ((s: string) => s)('fn');
export const TRIMMED = 'trimmed '.trim();
export default 'defaultexp';
