package proto

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"path"
	"regexp"
	"strings"
)

const (
	RequestLimit = 384 * 1024 * 1024
	ReplyLimit   = 48 * 1024 * 1024
	FileLimit    = 32 * 1024 * 1024
	MaxFiles     = 8000
	HeaderSize   = 7
	MaxPathLen   = 1024
	MaxErrLen    = 2048

	KindRegular    byte = 1
	KindExecutable byte = 2
	KindSymlink    byte = 3
	KindDelete     byte = 4

	RenderRoot = "modules/noosphere/taghmata/nixidy/manifests/prod"
	AppRoot    = "modules/taghmata/nixidy/apps/"
	TofuFile   = "modules/taghmata/tofunix.nix"
	LockFile   = ".terraform.lock.hcl"

	OpRender = "render"
	OpTofu   = "tofu"
)

var (
	Operations = []string{OpRender, OpTofu}

	pathPartRe  = regexp.MustCompile(`^[A-Za-z0-9._+@()-]+$`)
	ProvidersRe = regexp.MustCompile(
		`(?m)^[ \t]*"([a-z0-9-]+/[a-z0-9-]+)" = \{\n[ \t]*version = "([0-9]+\.[0-9]+\.[0-9]+)";\n[ \t]*hash = "(sha256-[A-Za-z0-9+/]{43}=)";\n[ \t]*\};`,
	)
)

type Record struct {
	Name string
	Kind byte
	Data []byte
}

type Span struct {
	Start int
	End   int
}

type ProviderPin struct {
	Full    Span
	Name    string
	Version []byte
	VerSpan Span
	Hash    []byte
	HashSp  Span
}

// GuestError marks a diagnostic already originated inside the guest VM so the
// broker can relay it without double-prefixing.
type GuestError struct {
	Message string
}

func (e *GuestError) Error() string {
	return "guest task failed: " + e.Message
}

func OpIndex(op string) (byte, bool) {
	for i, name := range Operations {
		if name == op {
			return byte(i), true
		}
	}
	return 0, false
}

func ReplaceSpan(data []byte, sp Span, value []byte) []byte {
	out := make([]byte, 0, len(data)-(sp.End-sp.Start)+len(value))
	out = append(out, data[:sp.Start]...)
	out = append(out, value...)
	out = append(out, data[sp.End:]...)
	return out
}

func findProviderPins(data []byte) []ProviderPin {
	matches := ProvidersRe.FindAllSubmatchIndex(data, -1)
	pins := make([]ProviderPin, 0, len(matches))
	for _, m := range matches {
		pins = append(pins, ProviderPin{
			Full:    Span{Start: m[0], End: m[1]},
			Name:    string(data[m[2]:m[3]]),
			Version: append([]byte(nil), data[m[4]:m[5]]...),
			VerSpan: Span{Start: m[4], End: m[5]},
			Hash:    append([]byte(nil), data[m[6]:m[7]]...),
			HashSp:  Span{Start: m[6], End: m[7]},
		})
	}
	return pins
}

func FindProviderPinAt(data []byte, offset int) (ProviderPin, bool) {
	if offset < 0 || offset > len(data) {
		return ProviderPin{}, false
	}
	m := ProvidersRe.FindSubmatchIndex(data[offset:])
	if m == nil {
		return ProviderPin{}, false
	}
	return ProviderPin{
		Full:    Span{Start: offset + m[0], End: offset + m[1]},
		Name:    string(data[offset+m[2] : offset+m[3]]),
		Version: append([]byte(nil), data[offset+m[4]:offset+m[5]]...),
		VerSpan: Span{Start: offset + m[4], End: offset + m[5]},
		Hash:    append([]byte(nil), data[offset+m[6]:offset+m[7]]...),
		HashSp:  Span{Start: offset + m[6], End: offset + m[7]},
	}, true
}

func ProviderChange(before, after []byte) (ProviderPin, error) {
	oldPins := make(map[string]ProviderPin)
	for _, p := range findProviderPins(before) {
		oldPins[p.Name] = p
	}
	var changed []ProviderPin
	for _, p := range findProviderPins(after) {
		if prev, ok := oldPins[p.Name]; ok && !bytes.Equal(p.Version, prev.Version) {
			changed = append(changed, p)
		}
	}
	if len(changed) != 1 {
		return ProviderPin{}, errors.New("provider task requires exactly one version change")
	}
	pin := changed[0]
	if !bytes.Equal(ReplaceSpan(before, oldPins[pin.Name].VerSpan, pin.Version), after) {
		return ProviderPin{}, errors.New("provider task accepts only the version change as input")
	}
	return pin, nil
}

func IsASCII(b []byte) bool {
	for _, c := range b {
		if c >= 0x80 {
			return false
		}
	}
	return true
}

func Parts(name string) ([]string, error) {
	if len(name) == 0 || len(name) > MaxPathLen {
		return nil, fmt.Errorf("invalid path: %q", name)
	}
	values := strings.Split(name, "/")
	for _, x := range values {
		if !pathPartRe.MatchString(x) {
			return nil, fmt.Errorf("invalid path: %q", name)
		}
		low := strings.ToLower(x)
		if low == "." || low == ".." || low == ".git" {
			return nil, fmt.Errorf("invalid path: %q", name)
		}
	}
	return values, nil
}

func SafeLink(name string, data []byte) error {
	if !IsASCII(data) || len(data) > MaxPathLen {
		return fmt.Errorf("invalid tracked symlink: %s", name)
	}
	target := string(data)
	if target == "" || strings.HasPrefix(target, "/") {
		return fmt.Errorf("invalid path: %q", target)
	}
	dir := ""
	if idx := strings.LastIndexByte(name, '/'); idx >= 0 {
		dir = name[:idx]
	}
	var joined string
	if dir == "" {
		joined = path.Clean(target)
	} else {
		joined = path.Clean(dir + "/" + target)
	}
	_, err := Parts(joined)
	return err
}

func OutputName(op, name string) (bool, error) {
	if _, err := Parts(name); err != nil {
		return false, err
	}
	if op == OpRender {
		return strings.HasPrefix(name, RenderRoot+"/") && strings.HasSuffix(name, ".yaml"), nil
	}
	return name == TofuFile || name == LockFile, nil
}

func ReadExact(r io.Reader, size int) ([]byte, error) {
	buf := make([]byte, size)
	if _, err := io.ReadFull(r, buf); err != nil {
		return nil, errors.New("truncated worker message")
	}
	return buf, nil
}

func Encode(w io.Writer, name string, kind byte, contents []byte) error {
	if _, err := Parts(name); err != nil {
		return err
	}
	rawName := []byte(name)
	if !IsASCII(rawName) || len(rawName) > MaxPathLen {
		return fmt.Errorf("invalid path: %q", name)
	}
	if len(contents) > FileLimit {
		return fmt.Errorf("file too large: %s", name)
	}
	var hdr [HeaderSize]byte
	hdr[0] = kind
	binary.BigEndian.PutUint16(hdr[1:3], uint16(len(rawName)))
	binary.BigEndian.PutUint32(hdr[3:7], uint32(len(contents)))
	if _, err := w.Write(hdr[:]); err != nil {
		return err
	}
	if _, err := w.Write(rawName); err != nil {
		return err
	}
	if len(contents) > 0 {
		if _, err := w.Write(contents); err != nil {
			return err
		}
	}
	return nil
}

func WriteTerminator(w io.Writer) error {
	var zero [HeaderSize]byte
	_, err := w.Write(zero[:])
	return err
}

func Decode(r io.Reader, budget int64, kinds map[byte]bool) ([]Record, error) {
	seen := make(map[string]struct{})
	var records []Record
	var hdr [HeaderSize]byte
	for {
		if _, err := io.ReadFull(r, hdr[:]); err != nil {
			return nil, errors.New("truncated worker message")
		}
		kind := hdr[0]
		length := int(binary.BigEndian.Uint16(hdr[1:3]))
		size := int64(binary.BigEndian.Uint32(hdr[3:7]))
		if kind == 0 && length == 0 && size == 0 {
			return records, nil
		}
		budget -= int64(HeaderSize) + int64(length) + size
		if !kinds[kind] || length <= 0 || length > MaxPathLen || size > FileLimit || budget < HeaderSize || len(seen) >= MaxFiles {
			return nil, errors.New("worker message exceeds record limits or uses an invalid file type")
		}
		if kind == KindDelete && size != 0 {
			return nil, errors.New("deletion contains file data")
		}
		rawName, err := ReadExact(r, length)
		if err != nil {
			return nil, err
		}
		if !IsASCII(rawName) {
			return nil, fmt.Errorf("invalid path: %q", string(rawName))
		}
		name := string(rawName)
		if _, err := Parts(name); err != nil {
			return nil, err
		}
		if _, dup := seen[name]; dup {
			return nil, fmt.Errorf("duplicate path: %s", name)
		}
		seen[name] = struct{}{}
		data, err := ReadExact(r, int(size))
		if err != nil {
			return nil, err
		}
		records = append(records, Record{Name: name, Kind: kind, Data: data})
	}
}

func SanitizePrintable(raw []byte) string {
	var b strings.Builder
	b.Grow(len(raw))
	for _, r := range string(raw) {
		if r >= ' ' && r <= '~' {
			b.WriteRune(r)
		} else {
			b.WriteByte(' ')
		}
	}
	return b.String()
}

func ReplyRecords(op string, r io.Reader) ([]Record, error) {
	magic, err := ReadExact(r, 4)
	if err != nil {
		return nil, err
	}
	if string(magic) == "ERR1" {
		rawLen, err := ReadExact(r, 2)
		if err != nil {
			return nil, err
		}
		size := int(binary.BigEndian.Uint16(rawLen))
		if size > MaxErrLen {
			return nil, errors.New("invalid worker diagnostic")
		}
		rawMsg, err := ReadExact(r, size)
		if err != nil {
			return nil, err
		}
		return nil, &GuestError{Message: SanitizePrintable(rawMsg)}
	}
	if string(magic) != "OUT1" {
		return nil, errors.New("VM did not return an artifact response")
	}
	records, err := Decode(r, ReplyLimit-4, map[byte]bool{
		KindRegular: true,
		KindDelete:  true,
	})
	if err != nil {
		return nil, err
	}
	names := make(map[string]struct{}, len(records))
	for _, rec := range records {
		names[rec.Name] = struct{}{}
	}
	for _, rec := range records {
		ok, err := OutputName(op, rec.Name)
		if err != nil {
			return nil, err
		}
		if !ok {
			return nil, fmt.Errorf("guest output path not allowed: %s", rec.Name)
		}
		if op != OpRender && rec.Kind != KindRegular {
			return nil, errors.New("provider artifacts cannot be deleted")
		}
		ancestor := path.Dir(rec.Name)
		for ancestor != "." && ancestor != "/" && ancestor != "" {
			if _, conflict := names[ancestor]; conflict {
				return nil, fmt.Errorf("conflicting guest output paths: %s, %s", ancestor, rec.Name)
			}
			ancestor = path.Dir(ancestor)
		}
	}
	if op == OpTofu {
		_, hasTofu := names[TofuFile]
		_, hasLock := names[LockFile]
		if len(names) != 2 || !hasTofu || !hasLock {
			return nil, errors.New("incomplete provider artifacts")
		}
	}
	return records, nil
}

func WriteReply(w io.Writer, records []Record) error {
	if _, err := w.Write([]byte("OUT1")); err != nil {
		return err
	}
	for _, rec := range records {
		if err := Encode(w, rec.Name, rec.Kind, rec.Data); err != nil {
			return err
		}
	}
	return WriteTerminator(w)
}

func WriteErr(w io.Writer, msg string) error {
	raw := []byte(msg)
	if len(raw) > MaxErrLen {
		raw = raw[len(raw)-MaxErrLen:]
	}
	var hdr [6]byte
	copy(hdr[:4], "ERR1")
	binary.BigEndian.PutUint16(hdr[4:6], uint16(len(raw)))
	if _, err := w.Write(hdr[:]); err != nil {
		return err
	}
	if len(raw) > 0 {
		_, err := w.Write(raw)
		return err
	}
	return nil
}
