package store

import (
	"fmt"
	"strings"

	"gopkg.in/yaml.v3"
)

// ReadAAAAPolicy распознаёт две политики комплекта, представимые флагом HA-профиля.
func ReadAAAAPolicy(data []byte) (bool, error) {
	doc, err := decodeYAML(data)
	if err != nil {
		return false, err
	}
	plugins := mapValue(rootOf(doc), "plugins")
	if plugins == nil || plugins.Kind != yaml.SequenceNode || len(plugins.Content) != 1 {
		return false, fmt.Errorf("ожидался один плагин aaaa_policy")
	}
	plugin := plugins.Content[0]
	args := mapValue(plugin, "args")
	if scalar(mapValue(plugin, "tag")) != "aaaa_policy" || scalar(mapValue(plugin, "type")) != "sequence" ||
		args == nil || args.Kind != yaml.SequenceNode || len(args.Content) != 1 {
		return false, fmt.Errorf("ожидалась последовательность aaaa_policy с одним правилом")
	}
	rule := args.Content[0]
	exec := strings.Fields(scalar(mapValue(rule, "exec")))
	match := mapValue(rule, "matches")
	if match == nil && len(exec) == 1 && exec[0] == "return" {
		return false, nil
	}
	if match != nil && match.Kind == yaml.SequenceNode && len(match.Content) == 1 {
		match = match.Content[0]
	}
	if strings.Join(exec, " ") == "reject 0" && strings.Join(strings.Fields(scalar(match)), " ") == "qtype 28" {
		return true, nil
	}
	return false, fmt.Errorf("политика AAAA не соответствует режимам block или pass")
}
