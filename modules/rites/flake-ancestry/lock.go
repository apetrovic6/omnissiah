package main

import (
	"encoding/json"
	"fmt"
	"maps"
	"slices"
)

type lockNode struct {
	inputs map[string]inputEdge
	locked *lockedSource

	pin      pin
	resolved map[string]resolvedEdge
}

// The default Go struct decoder matches fields case-insensitively. Nix lock
// keys are case-sensitive; a differently cased key must never shadow a pin.
func exactFields(blob []byte, fields map[string]any) error {
	var object map[string]json.RawMessage
	if err := json.Unmarshal(blob, &object); err != nil {
		return err
	}
	for name, field := range fields {
		if raw, ok := object[name]; ok {
			if err := json.Unmarshal(raw, field); err != nil {
				return fmt.Errorf("%s: %w", name, err)
			}
		}
	}
	return nil
}

func (n *lockNode) UnmarshalJSON(blob []byte) error {
	return exactFields(blob, map[string]any{"inputs": &n.inputs, "locked": &n.locked})
}

type inputEdge struct {
	node    string
	follows []string
}

func (e *inputEdge) UnmarshalJSON(b []byte) error {
	switch b[0] {
	case '"':
		return json.Unmarshal(b, &e.node)
	case '[':
		return json.Unmarshal(b, &e.follows)
	default:
		return fmt.Errorf("input edge must be a node name or a follows path")
	}
}

type resolvedEdge struct {
	node    *lockNode
	follows bool
}

func parseLock(blob []byte) (*lockNode, error) {
	var version int
	var rootName string
	var nodes map[string]*lockNode
	if err := exactFields(blob, map[string]any{"version": &version, "root": &rootName, "nodes": &nodes}); err != nil {
		return nil, err
	}
	root := nodes[rootName]
	if version != 7 || rootName == "" || root == nil || root.locked != nil {
		return nil, fmt.Errorf("expected a version 7 flake lock with an unlocked root node")
	}

	// A follows path is always resolved from the root (not from its owning
	// flake). Memoize edges, and reject cyclic follows that never name a node.
	type edgeKey struct {
		parent *lockNode
		name   string
	}
	resolving := make(map[edgeKey]bool)
	var resolve func(*lockNode, string) (resolvedEdge, error)
	resolve = func(parent *lockNode, name string) (resolvedEdge, error) {
		if result, ok := parent.resolved[name]; ok {
			return result, nil
		}
		key := edgeKey{parent, name}
		if resolving[key] || len(resolving) >= 1024 {
			return resolvedEdge{}, fmt.Errorf("cyclic or too deeply nested follows at %q", name)
		}
		input, ok := parent.inputs[name]
		if !ok || !sourcePart.MatchString(name) {
			return resolvedEdge{}, fmt.Errorf("missing or invalid input %q", name)
		}
		result := resolvedEdge{node: nodes[input.node], follows: input.follows != nil}
		if result.follows {
			resolving[key] = true
			defer delete(resolving, key)
			result.node = root
			for _, part := range input.follows {
				next, err := resolve(result.node, part)
				if err != nil {
					return resolvedEdge{}, fmt.Errorf("follows %q: %w", input.follows, err)
				}
				result.node = next.node
			}
		} else if input.node == "" || result.node == nil {
			return resolvedEdge{}, fmt.Errorf("input %q refers to a missing lock node", name)
		}
		if parent.resolved == nil {
			parent.resolved = make(map[string]resolvedEdge, len(parent.inputs))
		}
		parent.resolved[name] = result
		return result, nil
	}

	seen := map[*lockNode]bool{root: true}
	root.pin = pin{source: "local-root"}
	queue := []*lockNode{root}
	for len(queue) != 0 {
		node := queue[0]
		queue = queue[1:]
		for _, name := range slices.Sorted(maps.Keys(node.inputs)) {
			edge, err := resolve(node, name)
			if err != nil {
				return nil, err
			}
			if seen[edge.node] {
				continue
			}
			if edge.node.locked == nil || edge.node.locked.Type == "" {
				return nil, fmt.Errorf("input %q has no locked source", name)
			}
			edge.node.pin = edge.node.locked.normalize()
			seen[edge.node] = true
			queue = append(queue, edge.node)
		}
	}
	return root, nil
}

type retainedInput struct {
	path, owner string
	old, new    pin
}

func retainedInputs(oldRoot, newRoot *lockNode) ([]retainedInput, error) {
	if oldRoot == nil || newRoot == nil {
		return nil, nil
	}
	type nodePair struct{ old, new *lockNode }
	type visit struct {
		nodePair
		path, owner string
	}
	// Use a direct path for shared nodes when possible. Keep separate owners
	// for real direct edges so one root cannot waive another root's rollback.
	// Visiting node pairs within each owner also terminates graph cycles.
	const pairLimit = 100_000
	roots := nodePair{oldRoot, newRoot}
	direct := []visit{{nodePair: roots}}
	var aliases []visit
	seen := make(map[struct {
		nodePair
		owner string
	}]bool)
	directPairs := make(map[nodePair]bool)
	var retained []retainedInput
	for len(direct)+len(aliases) > 0 {
		var cur visit
		if len(direct) > 0 {
			cur, direct = direct[0], direct[1:]
		} else {
			cur, aliases = aliases[0], aliases[1:]
			// Nested aliases do not own a pin already checked directly.
			// A root alias cannot inherit a nested input's rollback waiver.
			if rootDirect, direct := directPairs[cur.nodePair]; direct && (rootDirect || cur.path != cur.owner) {
				continue
			}
		}
		key := struct {
			nodePair
			owner string
		}{cur.nodePair, cur.owner}
		if seen[key] {
			continue
		}
		seen[key] = true
		if len(seen) > pairLimit || len(cur.path) > 16<<10 {
			return nil, fmt.Errorf("paired lock graph exceeds complexity limit")
		}
		if cur.path != "" && (cur.path == cur.owner || cur.old.pin != cur.new.pin) {
			retained = append(retained, retainedInput{cur.path, cur.owner, cur.old.pin, cur.new.pin})
		}
		queue := func(name string, oldEdge, newEdge resolvedEdge) error {
			pair := nodePair{oldEdge.node, newEdge.node}
			if pair == roots {
				return nil
			}
			if len(direct)+len(aliases) >= pairLimit {
				return fmt.Errorf("paired lock graph exceeds complexity limit")
			}
			path, owner := name, cur.owner
			if cur.path == "" {
				owner = name
			} else {
				path = cur.path + "/" + name
			}
			next := visit{pair, path, owner}
			if oldEdge.follows || newEdge.follows {
				aliases = append(aliases, next)
			} else {
				directPairs[pair] = directPairs[pair] || cur.path == ""
				direct = append(direct, next)
			}
			return nil
		}

		var removed map[string][]resolvedEdge
		for _, name := range slices.Sorted(maps.Keys(cur.old.resolved)) {
			oldEdge := cur.old.resolved[name]
			if newEdge, ok := cur.new.resolved[name]; ok {
				if err := queue(name, oldEdge, newEdge); err != nil {
					return nil, err
				}
				continue
			}
			if oldEdge.node.pin.public {
				if removed == nil {
					removed = make(map[string][]resolvedEdge)
				}
				source := oldEdge.node.pin.source
				removed[source] = append(removed[source], oldEdge)
			}
		}
		if len(removed) != 0 {
			for _, name := range slices.Sorted(maps.Keys(cur.new.resolved)) {
				if _, exists := cur.old.resolved[name]; exists {
					continue
				}
				newEdge := cur.new.resolved[name]
				// Ambiguous rename? Require the new pin to pass against
				// each removed pin for that repository, not an arbitrary one.
				for _, oldEdge := range removed[newEdge.node.pin.source] {
					if err := queue(name, oldEdge, newEdge); err != nil {
						return nil, err
					}
				}
			}
		}
	}
	return retained, nil
}
