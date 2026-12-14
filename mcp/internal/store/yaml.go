package store

import (
	"bytes"
	"fmt"
	"io"

	"gopkg.in/yaml.v3"
)

func decodeYAML(data []byte) (*yaml.Node, error) {
	var doc yaml.Node
	dec := yaml.NewDecoder(bytes.NewReader(data))
	if err := dec.Decode(&doc); err != nil {
		return nil, fmt.Errorf("разбор yaml: %w", err)
	}
	if err := dec.Decode(&yaml.Node{}); err != io.EOF {
		if err != nil {
			return nil, fmt.Errorf("разбор после первого документа YAML: %w", err)
		}
		return nil, fmt.Errorf("ожидается только один документ YAML")
	}
	if doc.Kind != yaml.DocumentNode || len(doc.Content) != 1 || doc.Content[0].Kind != yaml.MappingNode {
		return nil, fmt.Errorf("yaml должен быть документом с корневым отображением")
	}
	if err := checkConfigNodes(&doc); err != nil {
		return nil, err
	}
	return &doc, nil
}

func checkConfigNodes(node *yaml.Node) error {
	// Редактор работает с независимыми узлами. Удаление якоря оставило бы
	// ссылку без цели, а правка якоря изменила бы и другие записи.
	if node.Kind == yaml.AliasNode {
		return fmt.Errorf("строка %d: замените ссылку YAML явным значением", node.Line)
	}
	if node.Kind == yaml.MappingNode {
		// mapValue сравнивает именно Value, независимо от кавычек и тега.
		seen := make(map[string]int, len(node.Content)/2)
		for i := 0; i < len(node.Content); i += 2 {
			key := node.Content[i]
			if key.Kind != yaml.ScalarNode {
				return fmt.Errorf("ожидается скалярный ключ YAML в строке %d", key.Line)
			}
			if key.ShortTag() == "!!merge" {
				return fmt.Errorf("строка %d: укажите объединяемые поля YAML явно", key.Line)
			}
			if first, ok := seen[key.Value]; ok {
				return fmt.Errorf("повтор ключа YAML в строках %d и %d", first, key.Line)
			}
			seen[key.Value] = key.Line
		}
	}
	for _, child := range node.Content {
		if err := checkConfigNodes(child); err != nil {
			return err
		}
	}
	return nil
}

func encodeYAML(doc *yaml.Node) ([]byte, error) {
	var buf bytes.Buffer
	enc := yaml.NewEncoder(&buf)
	enc.SetIndent(2)
	if err := enc.Encode(doc); err != nil {
		_ = enc.Close()
		return nil, err
	}
	if err := enc.Close(); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

func mapValue(node *yaml.Node, key string) *yaml.Node {
	if node == nil || node.Kind != yaml.MappingNode {
		return nil
	}
	for i := 0; i+1 < len(node.Content); i += 2 {
		if node.Content[i].Value == key {
			return node.Content[i+1]
		}
	}
	return nil
}

func mapSet(node *yaml.Node, key, value string) error {
	if node == nil || node.Kind != yaml.MappingNode {
		return fmt.Errorf("узел для ключа %s не является отображением YAML", key)
	}
	current := mapValue(node, key)
	if current == nil {
		node.Content = append(node.Content,
			&yaml.Node{Kind: yaml.ScalarNode, Tag: "!!str", Value: key},
			&yaml.Node{Kind: yaml.ScalarNode, Tag: "!!str", Value: value, Style: yaml.DoubleQuotedStyle},
		)
		return nil
	}
	if current.Kind != yaml.ScalarNode {
		return fmt.Errorf("поле %s не скаляр", key)
	}
	current.Tag = "!!str"
	current.Value = value
	if current.Style == 0 {
		current.Style = yaml.DoubleQuotedStyle
	}
	return nil
}

func mapDelete(node *yaml.Node, key string) {
	if node == nil || node.Kind != yaml.MappingNode {
		return
	}
	for i := 0; i+1 < len(node.Content); i += 2 {
		if node.Content[i].Value == key {
			node.Content = append(node.Content[:i], node.Content[i+2:]...)
			return
		}
	}
}

func rootOf(doc *yaml.Node) *yaml.Node {
	return doc.Content[0]
}
