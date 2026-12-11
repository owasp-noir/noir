package sub

import "github.com/gin-gonic/gin"

var Eng *gin.Engine

func V9() *gin.RouterGroup { return Eng.Group("/sv9") }
