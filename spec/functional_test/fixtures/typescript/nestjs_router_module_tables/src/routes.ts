import { Routes } from '@nestjs/core';
import { AdminModule, AuditModule, StaffModule } from './modules';

export const routes: Routes = [
  {
    path: '/admin',
    module: AdminModule,
    children: [{ path: 'staff', module: StaffModule }, AuditModule],
  },
];
