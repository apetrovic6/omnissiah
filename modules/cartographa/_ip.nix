# IPv4 arithmetic on builtins alone, without nixpkgs `lib`, so that
# ./_cartographa.nix (imported without nixpkgs) and ./_validate.nix can share
# it. An address becomes an integer; a range (`a-b`, or one address `a`) and a
# CIDR become `{ from; to; }`, both ends included.
let
  inherit (builtins)
    elemAt
    foldl'
    fromJSON
    genList
    match
    ;
  octet = "(0|[1-9][0-9]{0,2})";
  pow2 = k: foldl' (n: _: n * 2) 1 (genList (i: i) k);
in
rec {
  # The address as an integer, or null when it is not a dotted quad.
  parse =
    address:
    let
      octets = match "${octet}[.]${octet}[.]${octet}[.]${octet}" address;
      values = map fromJSON octets;
    in
    if !(builtins.isString address) || octets == null || !builtins.all (o: o <= 255) values then
      null
    else
      foldl' (n: o: n * 256 + o) 0 values;

  isAddress = address: parse address != null;

  # `a-b` or `a`, with both ends well formed; start after end is still a range
  # here, so that the checks can say which one it is.
  isRange =
    range:
    let
      ends = match "([^-]*)-([^-]*)" range;
    in
    builtins.isString range
    && (
      if ends == null then isAddress range else isAddress (elemAt ends 0) && isAddress (elemAt ends 1)
    );

  isCidr =
    cidr:
    let
      parts = match "([^/]*)/(0|[1-9][0-9]?)" cidr;
    in
    builtins.isString cidr
    && parts != null
    && isAddress (elemAt parts 0)
    && fromJSON (elemAt parts 1) <= 32;

  toInt =
    address:
    let
      n = parse address;
    in
    if n == null then throw "cartographa: '${toString address}' is not an IPv4 address" else n;

  range =
    range:
    let
      ends = match "([^-]*)-([^-]*)" range;
    in
    if ends == null then
      {
        from = toInt range;
        to = toInt range;
      }
    else
      {
        from = toInt (elemAt ends 0);
        to = toInt (elemAt ends 1);
      };

  cidr =
    cidr:
    let
      parts = match "([^/]*)/([0-9]+)" cidr;
      size = pow2 (32 - fromJSON (elemAt parts 1));
      base = toInt (elemAt parts 0);
      network = (base / size) * size;
    in
    {
      from = network;
      to = network + size - 1;
    };

  inRange = r: n: r.from <= n && n <= r.to;
  within = outer: inner: outer.from <= inner.from && inner.to <= outer.to;
  overlaps = a: b: a.from <= b.to && b.from <= a.to;

  show =
    n:
    builtins.concatStringsSep "." (
      map (shift: toString (n / pow2 shift - (n / pow2 (shift + 8)) * 256)) [
        24
        16
        8
        0
      ]
    );
  showRange = r: if r.from == r.to then show r.from else "${show r.from}-${show r.to}";
}
