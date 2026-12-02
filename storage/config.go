// SPDX-License-Identifier: MIT OR Apache-2.0

package storage

import (
	"encoding/json"
	"fmt"
	"maps"
	"slices"
	"strings"
)

// CredentialSourceMode identifies the variant of CredentialSource.
type CredentialSourceMode string

const (
	CredModeDefaultChain    CredentialSourceMode = "default_chain"
	CredModeProfile         CredentialSourceMode = "profile"
	CredModeCredentialsFile CredentialSourceMode = "credentials_file"
	CredModeInlineStatic    CredentialSourceMode = "inline_static"
	CredModeEnv             CredentialSourceMode = "env"
	CredModeInlineEnvMap    CredentialSourceMode = "inline_env_map"
	CredModeNone            CredentialSourceMode = "none"
)

// CredentialSource specifies how a provider resolves credentials.
// Its String and GoString methods expose only the source class (never profile
// names, file paths, env variable names, or secret values).
type CredentialSource struct {
	mode      CredentialSourceMode
	name      string
	path      string
	variables []string
	values    map[string]string
}

func CredentialDefaultChain() CredentialSource {
	return CredentialSource{mode: CredModeDefaultChain}
}

func CredentialProfile(name string) CredentialSource {
	return CredentialSource{mode: CredModeProfile, name: name}
}

func CredentialFile(path string) CredentialSource {
	return CredentialSource{mode: CredModeCredentialsFile, path: path}
}

func CredentialInlineStatic(values map[string]string) CredentialSource {
	return CredentialSource{mode: CredModeInlineStatic, values: maps.Clone(values)}
}

func CredentialEnv(variables []string) CredentialSource {
	return CredentialSource{mode: CredModeEnv, variables: slices.Clone(variables)}
}

func CredentialInlineEnvMap(values map[string]string) CredentialSource {
	return CredentialSource{mode: CredModeInlineEnvMap, values: maps.Clone(values)}
}

func (c CredentialSource) Mode() CredentialSourceMode {
	if c.mode == "" {
		return CredModeDefaultChain
	}
	return c.mode
}

func (c CredentialSource) ProfileName() string       { return c.name }
func (c CredentialSource) FilePath() string          { return c.path }
func (c CredentialSource) EnvVariables() []string    { return slices.Clone(c.variables) }
func (c CredentialSource) Values() map[string]string { return maps.Clone(c.values) }

func (c CredentialSource) Equal(other CredentialSource) bool {
	if c.Mode() != other.Mode() || c.name != other.name || c.path != other.path {
		return false
	}
	if !slices.Equal(c.variables, other.variables) {
		return false
	}
	return maps.Equal(c.values, other.values)
}

func (c CredentialSource) String() string {
	switch c.Mode() {
	case CredModeDefaultChain:
		return "DefaultChain"
	case CredModeProfile:
		return "Profile"
	case CredModeCredentialsFile:
		return "CredentialsFile"
	case CredModeInlineStatic:
		return "InlineStatic"
	case CredModeEnv:
		return "Env"
	case CredModeInlineEnvMap:
		return "InlineEnvMap"
	default:
		return string(c.mode)
	}
}

func (c CredentialSource) GoString() string {
	return "storage.CredentialSource(" + c.String() + ")"
}

func (c CredentialSource) MarshalJSON() ([]byte, error) {
	mode := c.Mode()
	switch mode {
	case CredModeDefaultChain:
		return json.Marshal(struct {
			Mode CredentialSourceMode `json:"mode"`
		}{Mode: mode})
	case CredModeProfile:
		return json.Marshal(struct {
			Mode CredentialSourceMode `json:"mode"`
			Name string               `json:"name"`
		}{Mode: mode, Name: c.name})
	case CredModeCredentialsFile:
		return json.Marshal(struct {
			Mode CredentialSourceMode `json:"mode"`
			Path string               `json:"path"`
		}{Mode: mode, Path: c.path})
	case CredModeEnv:
		vars := c.variables
		if vars == nil {
			vars = []string{}
		}
		return json.Marshal(struct {
			Mode      CredentialSourceMode `json:"mode"`
			Variables []string             `json:"variables"`
		}{Mode: mode, Variables: vars})
	case CredModeInlineStatic, CredModeInlineEnvMap:
		vals := c.values
		if vals == nil {
			vals = map[string]string{}
		}
		return json.Marshal(struct {
			Mode   CredentialSourceMode `json:"mode"`
			Values map[string]string    `json:"values"`
		}{Mode: mode, Values: vals})
	default:
		return nil, fmt.Errorf("storage: unsupported credential source mode %q", mode)
	}
}

func (c *CredentialSource) UnmarshalJSON(data []byte) error {
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(data, &raw); err != nil {
		return err
	}
	modeRaw, ok := raw["mode"]
	if !ok {
		return fmt.Errorf("storage: credential source missing mode")
	}
	var mode CredentialSourceMode
	if err := json.Unmarshal(modeRaw, &mode); err != nil {
		return err
	}
	switch mode {
	case CredModeDefaultChain:
		*c = CredentialDefaultChain()
	case CredModeProfile:
		var s struct {
			Name string `json:"name"`
		}
		if err := json.Unmarshal(data, &s); err != nil {
			return err
		}
		*c = CredentialProfile(s.Name)
	case CredModeCredentialsFile:
		var s struct {
			Path string `json:"path"`
		}
		if err := json.Unmarshal(data, &s); err != nil {
			return err
		}
		*c = CredentialFile(s.Path)
	case CredModeEnv:
		var s struct {
			Variables []string `json:"variables"`
		}
		if err := json.Unmarshal(data, &s); err != nil {
			return err
		}
		*c = CredentialEnv(s.Variables)
	case CredModeInlineStatic:
		var s struct {
			Values map[string]string `json:"values"`
		}
		if err := json.Unmarshal(data, &s); err != nil {
			return err
		}
		*c = CredentialInlineStatic(s.Values)
	case CredModeInlineEnvMap:
		var s struct {
			Values map[string]string `json:"values"`
		}
		if err := json.Unmarshal(data, &s); err != nil {
			return err
		}
		*c = CredentialInlineEnvMap(s.Values)
	default:
		return fmt.Errorf("storage: unknown credential source mode %q", mode)
	}
	return nil
}

// TargetConfig holds non-secret target configuration.
// Formatting sanitizes endpoint userinfo and omits raw Extra map entries.
type TargetConfig struct {
	Authority      *string           `json:"authority"`
	Container      *string           `json:"container"`
	RootPrefix     *string           `json:"root_prefix"`
	Region         *string           `json:"region"`
	Endpoint       *string           `json:"endpoint"`
	ForcePathStyle *bool             `json:"force_path_style"`
	Extra          map[string]string `json:"extra,omitempty"`
}

func (t TargetConfig) String() string {
	var ep string
	if t.Endpoint != nil {
		ep = SanitizeEndpoint(*t.Endpoint)
	}
	return fmt.Sprintf(
		"TargetConfig{authority:%v, container:%v, root_prefix:%v, region:%v, endpoint:%q, force_path_style:%v, extra_entries:%d}",
		derefStr(t.Authority),
		derefStr(t.Container),
		derefStr(t.RootPrefix),
		derefStr(t.Region),
		ep,
		derefBool(t.ForcePathStyle),
		len(t.Extra),
	)
}

func (t TargetConfig) GoString() string { return t.String() }

// ProviderConfig is the canonical provider configuration passed to provider constructors.
type ProviderConfig struct {
	Provider    ProviderKind     `json:"provider"`
	Target      TargetConfig     `json:"target"`
	Credentials CredentialSource `json:"credentials"`
}

func (p ProviderConfig) String() string {
	return fmt.Sprintf("ProviderConfig{provider:%s, target:%s, credentials:%s}", p.Provider, p.Target.String(), p.Credentials.String())
}

func (p ProviderConfig) GoString() string { return p.String() }

// SanitizeEndpoint strips URL userinfo (`user:pass@`) from endpoint strings.
func SanitizeEndpoint(endpoint string) string {
	schemeIdx := strings.Index(endpoint, "://")
	if schemeIdx < 0 {
		return endpoint
	}
	authStart := schemeIdx + 3
	rest := endpoint[authStart:]
	authEnd := len(endpoint)
	if sepIdx := strings.IndexAny(rest, "/?#"); sepIdx >= 0 {
		authEnd = authStart + sepIdx
	}
	authority := endpoint[authStart:authEnd]
	atIdx := strings.LastIndexByte(authority, '@')
	if atIdx < 0 {
		return endpoint
	}
	var b strings.Builder
	b.Grow(len(endpoint))
	b.WriteString(endpoint[:authStart])
	b.WriteString("***@")
	b.WriteString(authority[atIdx+1:])
	b.WriteString(endpoint[authEnd:])
	return b.String()
}

func derefStr(s *string) string {
	if s == nil {
		return "<nil>"
	}
	return *s
}

func derefBool(b *bool) string {
	if b == nil {
		return "<nil>"
	}
	if *b {
		return "true"
	}
	return "false"
}
