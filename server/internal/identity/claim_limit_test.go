package identity_test

import (
	"fmt"
	"testing"

	"github.com/drag0n-flyer/myApp/server/internal/testkit"
)

func TestLinkClaimMalformedIDsShareOneLimit(t *testing.T) {
	e := newSignupEnv(t)
	var last *testkit.Response
	for i := 0; i < 61; i++ { // the claim limit is 60 per minute
		last = e.c.Do(nil, "POST", fmt.Sprintf("/v1/link/not-a-uuid-%d/claim", i), map[string]string{"claimToken": "x"})
	}
	if last.Status != 429 {
		t.Fatalf("61st malformed claim: %s", last)
	}
}
