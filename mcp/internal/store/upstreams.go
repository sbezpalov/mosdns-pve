package store

import (
	"fmt"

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
	default:
		return "", "", fmt.Errorf("группа upstream должна быть local, doh, dot или ad")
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
	for _, plugin := range plugins.Content {
		tagNode := mapValue(plugin, "tag")
		if tagNode == nil {
			continue
		}
		group := groupForTag[tagNode.Value]
		if group == "" {
			continue
		}
		args := mapValue(plugin, "args")
		list := mapValue(args, "upstreams")
		if list == nil || list.Kind != yaml.SequenceNode {
			continue
		}
		for _, item := range list.Content {
			entry := Upstream{Group: group, Tag: scalar(mapValue(item, "tag")), Addr: scalar(mapValue(item, "addr")), DialAddr: scalar(mapValue(item, "dial_addr"))}
			if entry.Tag == "" || entry.Addr == "" {
				return nil, fmt.Errorf("upstream без tag или addr в группе %s", group)
			}
			out = append(out, entry)
		}
	}
	return out, nil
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
	list, err := upstreamList(doc, pluginTag)
	if err != nil {
		return nil, err
	}
	index := -1
	for i, item := range list.Content {
		if scalar(mapValue(item, "tag")) == checkedTag {
			index = i
			break
		}
	}
	switch action {
	case "add":
		if index >= 0 {
			return nil, fmt.Errorf("upstream %s уже есть", checkedTag)
		}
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
	return encodeYAML(doc)
}

func upstreamList(doc *yaml.Node, pluginTag string) (*yaml.Node, error) {
	plugins := mapValue(rootOf(doc), "plugins")
	if plugins == nil || plugins.Kind != yaml.SequenceNode {
		return nil, fmt.Errorf("в файле upstream нет списка plugins")
	}
	for _, plugin := range plugins.Content {
		if scalar(mapValue(plugin, "tag")) != pluginTag {
			continue
		}
		args := mapValue(plugin, "args")
		list := mapValue(args, "upstreams")
		if list == nil || list.Kind != yaml.SequenceNode {
			return nil, fmt.Errorf("у плагина %s нет списка upstreams", pluginTag)
		}
		return list, nil
	}
	return nil, fmt.Errorf("плагин %s не найден", pluginTag)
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
