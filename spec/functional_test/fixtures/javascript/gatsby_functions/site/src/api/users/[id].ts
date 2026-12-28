import type { GatsbyFunctionRequest, GatsbyFunctionResponse } from "gatsby"

export default function handler(req: GatsbyFunctionRequest, res: GatsbyFunctionResponse) {
  if (req.method === "POST") {
    res.json({ id: req.params.id, title: req.body.title, trace: req.headers["x-gatsby-trace"] })
  }
}
