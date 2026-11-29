const { z } = require("zod");
const schema = { enabled: z.boolean() };
exports.name = "exported";
module.exports.schema = schema;
