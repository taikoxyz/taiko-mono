package utils

import (
	"bytes"
	"compress/zlib"
	"fmt"
	"io"
	"math"

	"github.com/ethereum/go-ethereum/rlp"
)

// EncodeAndCompress RLP-encodes the provided data and returns the zlib-compressed bytes.
func EncodeAndCompress(data any) ([]byte, error) {
	b, err := rlp.EncodeToBytes(data)
	if err != nil {
		return nil, fmt.Errorf("failed to RLP encode: %w", err)
	}

	return Compress(b)
}

// Compress compresses the given txList bytes using zlib.
func Compress(txList []byte) ([]byte, error) {
	var b bytes.Buffer
	w := zlib.NewWriter(&b)

	if _, err := w.Write(txList); err != nil {
		return nil, err
	}

	if err := w.Close(); err != nil {
		return nil, err
	}

	return b.Bytes(), nil
}

// Decompress decompresses the given zlib bytes. A truncated or corrupt stream is an error.
func Decompress(compressedTxList []byte) ([]byte, error) {
	return DecompressWithLimit(compressedTxList, math.MaxInt)
}

// DecompressWithLimit decompresses the given txList bytes using zlib, and returns an error if the
// decompressed bytes are longer than maxBytes.
func DecompressWithLimit(compressedTxList []byte, maxBytes int) ([]byte, error) {
	r, err := zlib.NewReader(bytes.NewBuffer(compressedTxList))
	if err != nil {
		return nil, err
	}
	defer r.Close()

	// Read one byte past the limit to detect longer outputs, unless that would overflow.
	readLimit := int64(maxBytes)
	if readLimit < math.MaxInt64 {
		readLimit++
	}

	b, err := io.ReadAll(io.LimitReader(r, readLimit))
	if err != nil {
		return nil, err
	}
	if len(b) > maxBytes {
		return nil, fmt.Errorf("decompressed size exceeds %d bytes", maxBytes)
	}

	return b, nil
}
