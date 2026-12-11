import { Controller, Get } from '@nestjs/common';
import { routesV1 } from '../configs/app.routes';

@Controller(routesV1.version)
export class WalletsController {
  @Get(routesV1.wallet.root)
  findWallets() {
    return [];
  }
}
