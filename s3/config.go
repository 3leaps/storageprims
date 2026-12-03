// SPDX-License-Identifier: MIT OR Apache-2.0

package s3

import (
	"context"
	"net/http"
	"os"
	"strings"

	"github.com/3leaps/storageprims/storage"
	"github.com/aws/aws-sdk-go-v2/aws"
	awshttp "github.com/aws/aws-sdk-go-v2/aws/transport/http"
	"github.com/aws/aws-sdk-go-v2/config"
	"github.com/aws/aws-sdk-go-v2/credentials"
	"github.com/aws/aws-sdk-go-v2/service/s3"
	"github.com/aws/smithy-go/logging"
)

var (
	accessKeyCandidates = []string{
		"AWS_ACCESS_KEY_ID",
		"AWS_ACCESS_KEY",
		"access_key_id",
		"access_key",
	}
	secretKeyCandidates = []string{
		"AWS_SECRET_ACCESS_KEY",
		"AWS_SECRET_KEY",
		"secret_access_key",
		"secret_key",
	}
	sessionTokenCandidates = []string{
		"AWS_SESSION_TOKEN",
		"session_token",
		"token",
	}
)

func newHardenedHTTPClient() aws.HTTPClient {
	return awshttp.NewBuildableClient().WithTransportOptions(func(tr *http.Transport) {
		tr.Proxy = nil
	})
}

func validateCredentialSource(creds storage.CredentialSource) *storage.StorageError {
	op := storage.OpConfigureProvider
	if !creds.IsValid() {
		return storage.NewInvalidArgumentError(
			&op,
			"credentials.mode",
			"credential source must be explicitly configured",
		)
	}
	switch creds.Mode() {
	case storage.CredModeCredentialsFile:
		return storage.NewInvalidArgumentError(
			&op,
			"credentials.mode",
			"credential-file mode is not supported by the S3 provider",
		)
	case storage.CredModeProfile:
		name := creds.ProfileName()
		if strings.TrimSpace(name) == "" || hasASCIIControl(name) {
			return storage.NewInvalidArgumentError(
				&op,
				"credentials.name",
				"profile name must be non-empty and free of control characters",
			)
		}
	}
	return nil
}

func hasASCIIControl(s string) bool {
	for i := 0; i < len(s); i++ {
		if s[i] <= 0x1f || s[i] == 0x7f {
			return true
		}
	}
	return false
}

func credentialsFromValues(values map[string]string) (aws.CredentialsProvider, *storage.StorageError) {
	op := storage.OpConfigureProvider
	akid, ok := findFirstValue(values, accessKeyCandidates)
	if !ok {
		return nil, storage.NewInvalidArgumentError(
			&op,
			strings.Join(accessKeyCandidates, "|"),
			"required AWS credential value is missing",
		)
	}
	secret, ok := findFirstValue(values, secretKeyCandidates)
	if !ok {
		return nil, storage.NewInvalidArgumentError(
			&op,
			strings.Join(secretKeyCandidates, "|"),
			"required AWS credential value is missing",
		)
	}
	sessionTok, _ := findFirstValue(values, sessionTokenCandidates)
	return credentials.NewStaticCredentialsProvider(akid, secret, sessionTok), nil
}

func credentialsFromEnv(variables []string) (aws.CredentialsProvider, *storage.StorageError) {
	scoped := make(map[string]string, len(variables))
	for _, k := range variables {
		if val, ok := os.LookupEnv(k); ok {
			scoped[k] = val
		}
	}
	return credentialsFromValues(scoped)
}

func findFirstValue(values map[string]string, candidates []string) (string, bool) {
	if values == nil {
		return "", false
	}
	for _, c := range candidates {
		if v, ok := values[c]; ok {
			return v, true
		}
	}
	return "", false
}

func resolveRegion(explicit *string, scopedValues map[string]string) string {
	if explicit != nil && *explicit != "" {
		return *explicit
	}
	if scopedValues != nil {
		if r := scopedValues["AWS_REGION"]; r != "" {
			return r
		}
		if r := scopedValues["AWS_DEFAULT_REGION"]; r != "" {
			return r
		}
	}
	if r := os.Getenv("AWS_REGION"); r != "" {
		return r
	}
	if r := os.Getenv("AWS_DEFAULT_REGION"); r != "" {
		return r
	}
	return ""
}

func sharedProfileDefinesCredentials(sc config.SharedConfig) bool {
	return sc.Credentials.HasKeys() ||
		sc.RoleARN != "" ||
		sc.SourceProfileName != "" ||
		sc.CredentialSource != "" ||
		sc.CredentialProcess != "" ||
		sc.WebIdentityTokenFile != "" ||
		sc.SSOStartURL != "" ||
		sc.SSOSessionName != "" ||
		sc.SSOSession != nil ||
		sc.LoginSession != ""
}

func configSourcesDefineProfileCredentials(sources []any) bool {
	for _, src := range sources {
		if sc, ok := src.(config.SharedConfig); ok {
			if sharedProfileDefinesCredentials(sc) {
				return true
			}
		}
	}
	return false
}

func loadAWSConfig(ctx context.Context, cfg storage.ProviderConfig) (aws.Config, *storage.StorageError) {
	if ctx == nil {
		ctx = context.Background()
	}
	if stErr := validateCredentialSource(cfg.Credentials); stErr != nil {
		return aws.Config{}, stErr
	}

	httpClient := newHardenedHTTPClient()

	switch cfg.Credentials.Mode() {
	case storage.CredModeInlineStatic:
		credProv, stErr := credentialsFromValues(cfg.Credentials.Values())
		if stErr != nil {
			return aws.Config{}, stErr
		}
		return aws.Config{
			Region:      resolveRegion(cfg.Target.Region, nil),
			Credentials: credProv,
			HTTPClient:  httpClient,
			Logger:      logging.Nop{},
		}, nil

	case storage.CredModeInlineEnvMap:
		vals := cfg.Credentials.Values()
		credProv, stErr := credentialsFromValues(vals)
		if stErr != nil {
			return aws.Config{}, stErr
		}
		return aws.Config{
			Region:      resolveRegion(cfg.Target.Region, vals),
			Credentials: credProv,
			HTTPClient:  httpClient,
			Logger:      logging.Nop{},
		}, nil

	case storage.CredModeEnv:
		credProv, stErr := credentialsFromEnv(cfg.Credentials.EnvVariables())
		if stErr != nil {
			return aws.Config{}, stErr
		}
		return aws.Config{
			Region:      resolveRegion(cfg.Target.Region, nil),
			Credentials: credProv,
			HTTPClient:  httpClient,
			Logger:      logging.Nop{},
		}, nil

	case storage.CredModeProfile:
		profileName := cfg.Credentials.ProfileName()
		opts := []func(*config.LoadOptions) error{
			config.WithSharedConfigProfile(profileName),
			config.WithS3DisableMultiRegionAccessPoints(true),
			config.WithHTTPClient(httpClient),
			config.WithLogger(logging.Nop{}),
		}
		if cfg.Target.Region != nil && *cfg.Target.Region != "" {
			opts = append(opts, config.WithRegion(*cfg.Target.Region))
		}
		awsCfg, err := config.LoadDefaultConfig(ctx, opts...)
		if err != nil {
			return aws.Config{}, storage.NewInvalidCredentialsError(
				storage.ProviderS3,
				"failed to load configured AWS profile",
			)
		}
		if !configSourcesDefineProfileCredentials(awsCfg.ConfigSources) {
			return aws.Config{}, storage.NewInvalidCredentialsError(
				storage.ProviderS3,
				"configured AWS profile has no credential source",
			)
		}
		return awsCfg, nil

	case storage.CredModeDefaultChain:
		opts := []func(*config.LoadOptions) error{
			config.WithS3DisableMultiRegionAccessPoints(true),
			config.WithHTTPClient(httpClient),
			config.WithLogger(logging.Nop{}),
		}
		if cfg.Target.Region != nil && *cfg.Target.Region != "" {
			opts = append(opts, config.WithRegion(*cfg.Target.Region))
		}
		awsCfg, err := config.LoadDefaultConfig(ctx, opts...)
		if err != nil {
			return aws.Config{}, storage.NewInvalidCredentialsError(
				storage.ProviderS3,
				"failed to load default AWS configuration",
			)
		}
		return awsCfg, nil

	default:
		op := storage.OpConfigureProvider
		return aws.Config{}, storage.NewInvalidArgumentError(
			&op,
			"credentials.mode",
			"unsupported credential source mode",
		)
	}
}

func buildS3Clients(awsCfg aws.Config, target storage.TargetConfig) (regular *s3.Client, guarded *s3.Client) {
	usePathStyle := target.ForcePathStyle != nil && *target.ForcePathStyle
	var baseEndpoint *string
	if target.Endpoint != nil && *target.Endpoint != "" {
		ep := *target.Endpoint
		baseEndpoint = &ep
	}

	common := func(o *s3.Options) {
		o.UsePathStyle = usePathStyle
		o.DisableMultiRegionAccessPoints = true
		o.ContinueHeaderThresholdBytes = -1
		o.RequestChecksumCalculation = aws.RequestChecksumCalculationWhenRequired
		o.ResponseChecksumValidation = aws.ResponseChecksumValidationWhenRequired
		o.Logger = logging.Nop{}
		o.DisableLogOutputChecksumValidationSkipped = true
		if baseEndpoint != nil {
			o.BaseEndpoint = baseEndpoint
		}
	}

	regular = s3.NewFromConfig(awsCfg, common)
	guarded = s3.NewFromConfig(awsCfg, common, func(o *s3.Options) {
		o.Retryer = aws.NopRetryer{}
		o.RetryMaxAttempts = 1
	})
	return regular, guarded
}
