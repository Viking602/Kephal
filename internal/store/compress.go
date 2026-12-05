package store

import (
	"errors"
	"sync"

	"github.com/klauspost/compress/zstd"
)

const (
	codecRaw  = "raw"
	codecZstd = "zstd"

	maxZstdDecodeBytes = 64 << 20
)

var (
	zstdFastOnce sync.Once
	zstdFastEnc  *zstd.Encoder

	zstdArchiveOnce sync.Once
	zstdArchiveEnc  *zstd.Encoder

	zstdDecOnce sync.Once
	zstdDec     *zstd.Decoder
)

func zstdFastEncoder() *zstd.Encoder {
	zstdFastOnce.Do(func() {
		enc, err := zstd.NewWriter(nil, zstd.WithEncoderLevel(zstd.SpeedDefault))
		if err == nil {
			zstdFastEnc = enc
		}
	})
	return zstdFastEnc
}

func zstdArchiveEncoder() *zstd.Encoder {
	zstdArchiveOnce.Do(func() {
		enc, err := zstd.NewWriter(nil, zstd.WithEncoderLevel(zstd.SpeedBetterCompression))
		if err == nil {
			zstdArchiveEnc = enc
		}
	})
	return zstdArchiveEnc
}

func zstdDecoder() *zstd.Decoder {
	zstdDecOnce.Do(func() {
		dec, err := zstd.NewReader(nil, zstd.WithDecoderMaxMemory(maxZstdDecodeBytes))
		if err == nil {
			zstdDec = dec
		}
	})
	return zstdDec
}

func compressFast(raw []byte) ([]byte, error) {
	enc := zstdFastEncoder()
	if enc == nil {
		return nil, errors.New("zstd fast encoder unavailable")
	}
	return enc.EncodeAll(raw, make([]byte, 0, len(raw)/4+64)), nil
}

func compressArchive(raw []byte) ([]byte, error) {
	enc := zstdArchiveEncoder()
	if enc == nil {
		return nil, errors.New("zstd archive encoder unavailable")
	}
	return enc.EncodeAll(raw, make([]byte, 0, len(raw)/5+64)), nil
}

func decompressZstd(compressed []byte) ([]byte, error) {
	dec := zstdDecoder()
	if dec == nil {
		return nil, errors.New("zstd decoder unavailable")
	}
	out, err := dec.DecodeAll(compressed, nil)
	if err != nil {
		return nil, err
	}
	if len(out) > maxZstdDecodeBytes {
		return nil, errors.New("decompressed payload exceeds safety limit")
	}
	return out, nil
}
