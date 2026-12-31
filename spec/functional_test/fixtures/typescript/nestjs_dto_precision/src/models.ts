import { IsOptional as Optional, IsEnum } from 'class-validator';

export enum Role { Reader = 'reader', Writer = 'writer' }
export interface Common {
  'x-id': string;
  tags?: readonly (string | null)[];
}
type ListKey = 'x-id' | 'tags';
export type Search = Partial<Pick<Common, ListKey>> & { state?: Role };

export default class {
  @Optional()
  cursor: string;

  @IsEnum(Role)
  role: Role;
};
