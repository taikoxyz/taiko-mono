package encoding

import (
	"errors"
	"strings"
	"testing"

	"github.com/ethereum/go-ethereum/common"
	"github.com/stretchr/testify/require"
)

type testJSONError struct{}

func (e *testJSONError) Error() string { return common.Bytes2Hex(randomBytes(10)) }

func (e *testJSONError) ErrorData() interface{} { return "0x7bb2c129" }

type emptyTestJSONError struct{}

func (e *emptyTestJSONError) Error() string { return "execution reverted" }

func (e *emptyTestJSONError) ErrorData() interface{} { return "0x" }

func TestTryParsingCustomError(t *testing.T) {
	randomErr := common.Bytes2Hex(randomBytes(10))
	require.Equal(t, randomErr, TryParsingCustomError(errors.New(randomErr)).Error())

	err := TryParsingCustomError(errors.New(
		// SGX_INVALID_PROOF
		"VM Exception while processing transaction: reverted with an unrecognized custom error (return data: 0x7bb2c129)",
	))

	require.True(t, strings.HasPrefix(err.Error(), "SGX_INVALID_PROOF"))

	err = TryParsingCustomError(&testJSONError{})

	require.True(t, strings.HasPrefix(err.Error(), "SGX_INVALID_PROOF"))

	err = TryParsingCustomError(&emptyTestJSONError{})

	require.Equal(t, err.Error(), "execution reverted")
}
