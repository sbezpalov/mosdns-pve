package store

import (
	"fmt"
	"strings"

	"github.com/sbezpalov/mosdns-pve/mcp/internal/validate"
	"gopkg.in/yaml.v3"
)

// Upstream — один адрес из forward-local.yaml или forward-foreign.yaml.
type Upstream struct {
	Group    string `json:"group"`
	Tag      string `json:"tag"`
	Addr     string `json:"addr"`
	DialAddr string `json:"dial_addr,omitempty"`
}

// UpstreamFile сообщает, в каком файле и у какого плагина лежит группа.
func UpstreamFile(group string) (relPath, pluginTag string, err error) {
	switch group {
	case "local":
		return "conf.d/forward-local.yaml", "forward_local", nil
	case "doh":
		return "conf.d/forward-foreign.yaml", "forward_doh", nil
	case "dot":
		return "conf.d/forward-foreign.yaml", "forward_dot", nil
	case "ad":
		return "conf.d/forward-ad.yaml", "forward_ad", nil
	case "router":
		return "conf.d/forward-router.yaml", "forward_router", nil
	default:
		return "", "", fmt.Errorf("группа upstream должна быть local, doh, dot, ad или router")
	}
}

// ReadUpstreams читает upstream одного файла. groupForTag сопоставляет тег плагина группе.
func ReadUpstreams(data []byte, groupForTag map[string]string) ([]Upstream, error) {
	doc, err := decodeYAML(data)
	if err != nil {
		return nil, err
	}
	plugins := mapValue(rootOf(doc), "plugins")
	if plugins == nil || plugins.Kind != yaml.SequenceNode {
		return nil, fmt.Errorf("в файле upstream нет списка plugins")
	}
	var out []Upstream
	seen := make(map[string]bool)
	for _, plugin := range plugins.Content {
		tagNode := mapValue(plugin, "tag")
		if tagNode == nil {
			continue
		}
		group := groupForTag[tagNode.Value]
		if group == "" {
			continue
		}
		if seen[tagNode.Value] {
			return nil, fmt.Errorf("повторный плагин %s", tagNode.Value)
		}
		seen[tagNode.Value] = true
		args := mapValue(plugin, "args")
		list := mapValue(args, "upstreams")
		if list == nil || list.Kind != yaml.SequenceNode || len(list.Content) == 0 {
			return nil, fmt.Errorf("у плагина %s нет непустого списка upstreams", tagNode.Value)
		}
		for _, item := range list.Content {
			if dial := mapValue(item, "dial_addr"); dial != nil && dial.Kind != yaml.ScalarNode {
				return nil, fmt.Errorf("dial_addr в группе %s должен быть скаляром", group)
			}
			entry := Upstream{Group: group, Tag: scalar(mapValue(item, "tag")), Addr: scalar(mapValue(item, "addr")), DialAddr: scalar(mapValue(item, "dial_addr"))}
			if entry.Tag == "" || entry.Addr == "" {
				return nil, fmt.Errorf("upstream без tag или addr в группе %s", group)
			}
			out = append(out, entry)
		}
	}
	return out, nil
}

// MergeForeignGroup сохраняет цепочку получателя при замене одной группы.
// При добавлении второй группы нужна новая цепочка с fallback, но параметры
// существующей группы берём целиком, включая поля вне схемы HA-профиля.
func MergeForeignGroup(current, generated []byte, group string) ([]byte, error) {
	requested, other := "forward_doh", "forward_dot"
	if group == "dot" {
		requested, other = other, requested
	} else if group != "doh" {
		return nil, fmt.Errorf("ожидалась группа doh или dot")
	}
	old, err := decodeYAML(current)
	if err != nil {
		return nil, err
	}
	next, err := decodeYAML(generated)
	if err != nil {
		return nil, err
	}
	plugins := mapValue(rootOf(old), "plugins")
	if plugins == nil || plugins.Kind != yaml.SequenceNode {
		return nil, fmt.Errorf("в файле upstream нет списка plugins")
	}
	seen := map[string]bool{}
	for _, plugin := range plugins.Content {
		tag := scalar(mapValue(plugin, "tag"))
		if tag != requested && tag != other && tag != "forward_foreign" {
			continue
		}
		if seen[tag] {
			return nil, fmt.Errorf("повторный плагин %s", tag)
		}
		seen[tag] = true
		if tag != "forward_foreign" {
			_, list, err := upstreamPlugin(old, tag)
			if err != nil || len(list.Content) == 0 {
				return nil, fmt.Errorf("у плагина %s нет непустого списка upstreams", tag)
			}
		}
	}
	dst, src, tag := next, old, other
	if seen[requested] && seen["forward_foreign"] {
		dst, src, tag = old, next, requested
	} else if !seen[other] {
		return generated, nil
	}
	from, _, err := upstreamPlugin(src, tag)
	if err != nil {
		return nil, err
	}
	to, _, err := upstreamPlugin(dst, tag)
	if err != nil {
		return nil, err
	}
	*to = *from
	return encodeYAML(dst)
}

// MutateUpstream меняет список upstream выбранного плагина.
// dialAddr пустой при update оставляет прежний dial_addr, если clearDial=false.
func MutateUpstream(data []byte, group, action, tag, addr, dialAddr string, clearDial ...bool) ([]byte, error) {
	shouldClearDial := len(clearDial) > 0 && clearDial[0]
	if err := validate.OneOf("действие", action, "add", "update", "delete"); err != nil {
		return nil, err
	}
	_, pluginTag, err := UpstreamFile(group)
	if err != nil {
		return nil, err
	}
	checkedTag, err := validate.Tag(tag)
	if err != nil {
		return nil, err
	}
	checkedAddr := ""
	checkedDial := ""
	if action != "delete" {
		checkedAddr, err = validate.UpstreamAddr(group, addr)
		if err != nil {
			return nil, err
		}
		if !shouldClearDial {
			checkedDial, err = validate.DialAddr(dialAddr)
			if err != nil {
				return nil, err
			}
		}
	}
	doc, err := decodeYAML(data)
	if err != nil {
		return nil, err
	}
	argsNode, list, err := upstreamPlugin(doc, pluginTag)
	if err != nil {
		return nil, err
	}
	index := -1
	for i, item := range list.Content {
		existing := scalar(mapValue(item, "tag"))
		if !strings.EqualFold(strings.TrimSpace(existing), checkedTag) {
			continue
		}
		if action == "add" {
			return nil, fmt.Errorf("upstream %s уже есть", checkedTag)
		}
		if existing != checkedTag || index >= 0 {
			return nil, fmt.Errorf("для изменения нужен уникальный тег с точным написанием %s", checkedTag)
		}
		index = i
	}
	switch action {
	case "add":
		list.Content = append(list.Content, upstreamNode(checkedTag, checkedAddr, checkedDial))
	case "update":
		if index < 0 {
			return nil, fmt.Errorf("upstream %s не найден", checkedTag)
		}
		item := list.Content[index]
		if item.Kind != yaml.MappingNode {
			return nil, fmt.Errorf("upstream %s не является отображением YAML", checkedTag)
		}
		if err := mapSet(item, "addr", checkedAddr); err != nil {
			return nil, err
		}
		if shouldClearDial {
			mapDelete(item, "dial_addr")
		} else if checkedDial != "" {
			if err := mapSet(item, "dial_addr", checkedDial); err != nil {
				return nil, err
			}
		}
	case "delete":
		if index < 0 {
			return nil, fmt.Errorf("upstream %s не найден", checkedTag)
		}
		if len(list.Content) == 1 {
			return nil, fmt.Errorf("нельзя удалить последний upstream группы %s", group)
		}
		list.Content = append(list.Content[:index], list.Content[index+1:]...)
	}
	if (group == "ad" || group == "router") && argsNode != nil && argsNode.Kind == yaml.MappingNode {
		if len(list.Content) >= 2 {
			if err := mapSetInt(argsNode, "concurrent", "2"); err != nil {
				return nil, err
			}
		} else {
			mapDelete(argsNode, "concurrent")
		}
	}
	return encodeYAML(doc)
}

func upstreamPlugin(doc *yaml.Node, pluginTag string) (argsNode, list *yaml.Node, err error) {
	plugins := mapValue(rootOf(doc), "plugins")
	if plugins == nil || plugins.Kind != yaml.SequenceNode {
		return nil, nil, fmt.Errorf("в файле upstream нет списка plugins")
	}
	for _, plugin := range plugins.Content {
		if scalar(mapValue(plugin, "tag")) != pluginTag {
			continue
		}
		if argsNode != nil {
			return nil, nil, fmt.Errorf("повторный плагин %s", pluginTag)
		}
		argsNode = mapValue(plugin, "args")
		list = mapValue(argsNode, "upstreams")
		if list == nil || list.Kind != yaml.SequenceNode {
			return nil, nil, fmt.Errorf("у плагина %s нет списка upstreams", pluginTag)
		}
	}
	if argsNode == nil {
		return nil, nil, fmt.Errorf("плагин %s не найден", pluginTag)
	}
	return argsNode, list, nil
}

func mapSetInt(m *yaml.Node, key, value string) error {
	if m == nil || m.Kind != yaml.MappingNode {
		return fmt.Errorf("узел %s не является отображением YAML", key)
	}
	for i := 0; i+1 < len(m.Content); i += 2 {
		if m.Content[i].Value == key {
			m.Content[i+1].Kind = yaml.ScalarNode
			m.Content[i+1].Tag = "!!int"
			m.Content[i+1].Value = value
			return nil
		}
	}
	m.Content = append(m.Content,
		&yaml.Node{Kind: yaml.ScalarNode, Tag: "!!str", Value: key},
		&yaml.Node{Kind: yaml.ScalarNode, Tag: "!!int", Value: value},
	)
	return nil
}

func upstreamNode(tag, addr, dial string) *yaml.Node {
	node := &yaml.Node{Kind: yaml.MappingNode}
	_ = mapSet(node, "tag", tag)
	_ = mapSet(node, "addr", addr)
	if dial != "" {
		_ = mapSet(node, "dial_addr", dial)
	}
	return node
}
