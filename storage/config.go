// SPDX-License-Identifier: MIT OR Apache-2.0

package storage

import (
	"encoding/json"
	"errors"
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
	CredModeInlineEnvMap    CredentialSourceMode = "inline_env_map" // #nosec G101 -- protocol enum identifier, not a credential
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
	return c.mode
}

// IsValid reports whether c holds an explicitly configured CredentialSource
// variant (never true for the zero value or probe-only CredModeNone).
func (c CredentialSource) IsValid() bool {
	switch c.mode {
	case CredModeDefaultChain, CredModeProfile, CredModeCredentialsFile,
		CredModeInlineStatic, CredModeEnv, CredModeInlineEnvMap:
		return true
	default:
		return false
	}
}

func (c CredentialSource) ProfileName() string       { return c.name }
func (c CredentialSource) FilePath() string          { return c.path }
func (c CredentialSource) EnvVariables() []string    { return slices.Clone(c.variables) }
func (c CredentialSource) Values() map[string]string { return maps.Clone(c.values) }

func (c CredentialSource) Equal(other CredentialSource) bool {
	if c.mode != other.mode || c.name != other.name || c.path != other.path {
		return false
	}
	if !slices.Equal(c.variables, other.variables) {
		return false
	}
	return maps.Equal(c.values, other.values)
}

func (c CredentialSource) String() string {
	switch c.mode {
	case "":
		return "Unconfigured"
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
	switch c.mode {
	case CredModeDefaultChain:
		return json.Marshal(struct {
			Mode CredentialSourceMode `json:"mode"`
		}{Mode: c.mode})
	case CredModeProfile:
		return json.Marshal(struct {
			Mode CredentialSourceMode `json:"mode"`
			Name string               `json:"name"`
		}{Mode: c.mode, Name: c.name})
	case CredModeCredentialsFile:
		return json.Marshal(struct {
			Mode CredentialSourceMode `json:"mode"`
			Path string               `json:"path"`
		}{Mode: c.mode, Path: c.path})
	case CredModeEnv:
		vars := c.variables
		if vars == nil {
			vars = []string{}
		}
		return json.Marshal(struct {
			Mode      CredentialSourceMode `json:"mode"`
			Variables []string             `json:"variables"`
		}{Mode: c.mode, Variables: vars})
	case CredModeInlineStatic, CredModeInlineEnvMap:
		vals := c.values
		if vals == nil {
			vals = map[string]string{}
		}
		return json.Marshal(struct {
			Mode   CredentialSourceMode `json:"mode"`
			Values map[string]string    `json:"values"`
		}{Mode: c.mode, Values: vals})
	default:
		return nil, errors.New("storage: invalid or unconfigured credential source mode")
	}
}

func (c *CredentialSource) UnmarshalJSON(data []byte) error {
	fields, err := decodeUniqueJSONObject(data)
	if err != nil {
		return err
	}
	modeStr, err := decodeRequiredString(fields, "mode")
	if err != nil {
		return err
	}
	mode := CredentialSourceMode(modeStr)
	switch mode {
	case CredModeDefaultChain:
		*c = CredentialDefaultChain()
	case CredModeProfile:
		name, err := decodeRequiredString(fields, "name")
		if err != nil {
			return err
		}
		*c = CredentialProfile(name)
	case CredModeCredentialsFile:
		path, err := decodeRequiredString(fields, "path")
		if err != nil {
			return err
		}
		*c = CredentialFile(path)
	case CredModeEnv:
		rawVars, ok := fields["variables"]
		if !ok {
			return fmt.Errorf("storage: credential source env missing required field \"variables\"")
		}
		vars, err := decodeStringSliceNoNulls(rawVars, "variables")
		if err != nil {
			return err
		}
		*c = CredentialEnv(vars)
	case CredModeInlineStatic:
		rawVals, ok := fields["values"]
		if !ok {
			return fmt.Errorf("storage: credential source inline_static missing required field \"values\"")
		}
		vals, err := decodeStringMapNoNulls(rawVals, "values")
		if err != nil {
			return err
		}
		*c = CredentialInlineStatic(vals)
	case CredModeInlineEnvMap:
		rawVals, ok := fields["values"]
		if !ok {
			return fmt.Errorf("storage: credential source inline_env_map missing required field \"values\"")
		}
		vals, err := decodeStringMapNoNulls(rawVals, "values")
		if err != nil {
			return err
		}
		*c = CredentialInlineEnvMap(vals)
	default:
		return errors.New("storage: unknown credential source mode")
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

func (t *TargetConfig) UnmarshalJSON(data []byte) error {
	fields, err := decodeUniqueJSONObject(data)
	if err != nil {
		return err
	}
	authority, err := decodeOptionalStringPtr(fields, "authority")
	if err != nil {
		return err
	}
	container, err := decodeOptionalStringPtr(fields, "container")
	if err != nil {
		return err
	}
	rootPrefix, err := decodeOptionalStringPtr(fields, "root_prefix")
	if err != nil {
		return err
	}
	region, err := decodeOptionalStringPtr(fields, "region")
	if err != nil {
		return err
	}
	endpoint, err := decodeOptionalStringPtr(fields, "endpoint")
	if err != nil {
		return err
	}
	forcePathStyle, err := decodeOptionalBoolPtr(fields, "force_path_style")
	if err != nil {
		return err
	}
	var extra map[string]string
	if rawExtra, ok := fields["extra"]; ok {
		extra, err = decodeStringMapNoNulls(rawExtra, "extra")
		if err != nil {
			return err
		}
	}
	*t = TargetConfig{
		Authority:      authority,
		Container:      container,
		RootPrefix:     rootPrefix,
		Region:         region,
		Endpoint:       endpoint,
		ForcePathStyle: forcePathStyle,
		Extra:          extra,
	}
	return nil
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

func (p ProviderConfig) MarshalJSON() ([]byte, error) {
	if !p.Provider.IsValid() {
		return nil, errors.New("storage: invalid provider kind")
	}
	if !p.Credentials.IsValid() {
		return nil, errors.New("storage: invalid or unconfigured credentials")
	}
	return json.Marshal(struct {
		Provider    ProviderKind     `json:"provider"`
		Target      TargetConfig     `json:"target"`
		Credentials CredentialSource `json:"credentials"`
	}{
		Provider:    p.Provider,
		Target:      p.Target,
		Credentials: p.Credentials,
	})
}

func (p *ProviderConfig) UnmarshalJSON(data []byte) error {
	fields, err := decodeUniqueJSONObject(data)
	if err != nil {
		return err
	}
	rawProv, ok := fields["provider"]
	if !ok || isJSONNull(rawProv) {
		return fmt.Errorf("storage: provider config missing required field \"provider\"")
	}
	rawTarget, ok := fields["target"]
	if !ok || isJSONNull(rawTarget) {
		return fmt.Errorf("storage: provider config missing required field \"target\"")
	}
	rawCreds, ok := fields["credentials"]
	if !ok || isJSONNull(rawCreds) {
		return fmt.Errorf("storage: provider config missing required field \"credentials\"")
	}
	var prov ProviderKind
	if err := prov.UnmarshalJSON(rawProv); err != nil {
		return err
	}
	var target TargetConfig
	if err := target.UnmarshalJSON(rawTarget); err != nil {
		return err
	}
	var creds CredentialSource
	if err := creds.UnmarshalJSON(rawCreds); err != nil {
		return err
	}
	*p = ProviderConfig{
		Provider:    prov,
		Target:      target,
		Credentials: creds,
	}
	return nil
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
