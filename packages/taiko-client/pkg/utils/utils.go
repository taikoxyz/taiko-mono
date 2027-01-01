package utils

import (
	"github.com/modern-go/reflect2"
)

func IsNil(i interface{}) bool {
	return reflect2.IsNil(i)
}
