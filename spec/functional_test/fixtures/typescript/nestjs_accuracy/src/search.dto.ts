import { QueryField } from './fields';

export class SearchDto {
  [QueryField.Search]?: string;
}
