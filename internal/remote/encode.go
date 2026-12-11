package remote

import (
	"encoding/base64"
	"strings"
	"unicode/utf16"
)

func encodeBase64Bytes(data []byte) []byte {
	encoded := base64.StdEncoding.EncodeToString(data)
	return []byte(strings.Join(splitEvery(encoded, 76), "\n"))
}

func encodeUTF16LEBase64(s string) string {
	units := utf16.Encode([]rune(s))
	data := make([]byte, len(units)*2)
	for i, unit := range units {
		data[i*2] = byte(unit)
		data[i*2+1] = byte(unit >> 8)
	}
	return base64.StdEncoding.EncodeToString(data)
}

func splitEvery(s string, size int) []string {
	if size <= 0 {
		return []string{s}
	}
	var parts []string
	for len(s) > size {
		parts = append(parts, s[:size])
		s = s[size:]
	}
	return append(parts, s)
}
