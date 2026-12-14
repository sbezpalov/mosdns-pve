package store

import (
	"fmt"
	"net"

	"github.com/sbezpalov/mosdns-pve/mcp/internal/validate"
	"gopkg.in/yaml.v3"
)

// ListenAddresses — адреса из config.yaml. API только читается.
type ListenAddresses struct {
	API string `json:"api"`
	UDP string `json:"udp"`
	TCP string `json:"tcp"`
}

// ReadListen достаёт api.http и listen серверов UDP/TCP.
func ReadListen(data []byte) (ListenAddresses, error) {
	doc, err := decodeYAML(data)
	if err != nil {
		return ListenAddresses{}, err
	}
	return listenFrom(doc)
}

func listenFrom(doc *yaml.Node) (ListenAddresses, error) {
	root := rootOf(doc)
	var out ListenAddresses
	if api := mapValue(root, "api"); api != nil {
		if httpNode := mapValue(api, "http"); httpNode != nil {
			out.API = httpNode.Value
		}
	}
	plugins := mapValue(root, "plugins")
	if plugins == nil || plugins.Kind != yaml.SequenceNode {
		return ListenAddresses{}, fmt.Errorf("в config.yaml нет списка plugins")
	}
	for _, item := range plugins.Content {
		kind := ""
		if typeNode := mapValue(item, "type"); typeNode != nil {
			kind = typeNode.Value
		}
		switch kind {
		case "udp_server":
			out.UDP = scalar(mapValue(mapValue(item, "args"), "listen"))
		case "tcp_server":
			out.TCP = scalar(mapValue(mapValue(item, "args"), "listen"))
		}
	}
	if out.API == "" || out.UDP == "" || out.TCP == "" {
		return ListenAddresses{}, fmt.Errorf("в config.yaml не найдены api.http, udp_server.listen или tcp_server.listen")
	}
	return out, nil
}

func scalar(node *yaml.Node) string {
	if node == nil {
		return ""
	}
	return node.Value
}

// SetDNSListen меняет listen у udp_server и tcp_server на один адрес.
// Поле api.http не меняется. Если оно уже не на loopback, правка отклоняется:
// API mosdns в этом комплекте без авторизации.
func SetDNSListen(data []byte, addr string) ([]byte, error) {
	checked, err := validate.Listen(addr)
	if err != nil {
		return nil, err
	}
	doc, err := decodeYAML(data)
	if err != nil {
		return nil, err
	}
	current, err := listenFrom(doc)
	if err != nil {
		return nil, err
	}
	apiPort, ok := validate.LoopbackPort(current.API)
	if !ok {
		return nil, fmt.Errorf("для api.http нужен адрес loopback с портом от 1 до 65535")
	}
	_, dnsPort, err := net.SplitHostPort(checked)
	if err != nil {
		return nil, err
	}
	if apiPort == dnsPort {
		return nil, fmt.Errorf("порт %s занят API mosdns (%s) и через этот инструмент не меняется", apiPort, current.API)
	}
	plugins := mapValue(rootOf(doc), "plugins")
	changed := 0
	for _, item := range plugins.Content {
		typeNode := mapValue(item, "type")
		if typeNode == nil || (typeNode.Value != "udp_server" && typeNode.Value != "tcp_server") {
			continue
		}
		args := mapValue(item, "args")
		if args == nil {
			return nil, fmt.Errorf("у %s нет args", typeNode.Value)
		}
		if err := mapSet(args, "listen", checked); err != nil {
			return nil, err
		}
		changed++
	}
	if changed != 2 {
		return nil, fmt.Errorf("ожидались udp_server и tcp_server, изменено %d", changed)
	}
	after, err := listenFrom(doc)
	if err != nil {
		return nil, err
	}
	if after.API != current.API {
		return nil, fmt.Errorf("правка listen затронула api.http")
	}
	if after.UDP != checked || after.TCP != checked {
		return nil, fmt.Errorf("listen не установлен: udp=%s tcp=%s", after.UDP, after.TCP)
	}
	return encodeYAML(doc)
}
