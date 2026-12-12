import { Controller, Get } from '@nestjs/common';
import { SCOPED_USERS, ORDERS } from './scoped';
import def from './defmod';

@Controller(SCOPED_USERS)
export class ScopedUsersController { @Get('list') list() {} }

// A runtime value: no prefix is guessed from the nested literal.
@Controller(ORDERS)
export class ScopedOrdersController { @Get('orders-list') list() {} }

@Controller('base')
export class DefaultShadowController { @Get(`${def}/t`) t() {} }
