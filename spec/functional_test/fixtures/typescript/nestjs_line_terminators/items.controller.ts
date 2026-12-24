import { Controller, Get, Post } from "@nestjs/common";
// old @Controller("/api")
export class ItemsController {
  // @Get("/ghost") @Get("/live")
  live() { return "ok"; }
  // old@Post("/after-cr")
  create() { return "ok"; }
}
