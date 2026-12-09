import { z } from 'zod';
import { createZodDto } from 'nestjs-zod';

const DeleteUsersSchema = z
  .object({
    personId: z.string(),
    sharedWithId: z.string(),
    sharedById: z.string().optional(),
  })
  .array();

export class DeleteUsersDto extends createZodDto(DeleteUsersSchema) {}
