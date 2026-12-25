import { pageBase as paginate } from './page-base';

const LIMITS = { size: 10 };

export class PageDto extends paginate(LIMITS.size) {
  seen?: boolean;
}
