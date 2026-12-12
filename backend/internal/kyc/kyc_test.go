package kyc

import "testing"

func TestSameName(t *testing.T) {
	for _, c := range []struct {
		a, b string
		want bool
	}{
		{"Adaeze Okafor", "OKAFOR Adaeze", true},
		{"Adaeze Chioma Okafor", "Adaeze Okafor", true},
		{"Adaeze Okafor", "Adaeze Okonkwo", false},
		{"Adaeze", "Adaeze Okafor", false},
		{"Oluwaseun Adé-Bayo", "oluwaseun adé bayo", true},
		{"", "Adaeze Okafor", false},
	} {
		if got := SameName(c.a, c.b); got != c.want {
			t.Errorf("SameName(%q, %q) = %v", c.a, c.b, got)
		}
	}
}

func TestTierFor(t *testing.T) {
	p := DefaultPolicy()
	for _, c := range []struct {
		bvn, nin, addr bool
		want           int
	}{
		{false, false, false, 1}, {true, false, false, 2}, {false, true, false, 2}, {true, true, false, 3},
	} {
		if got := p.tierFor(c.bvn, c.nin, c.addr); got != c.want {
			t.Errorf("tierFor(%v, %v, %v) = %d", c.bvn, c.nin, c.addr, got)
		}
	}
	// A stricter policy: tier 1 accounts need an ID for tier 2, and tier 3
	// needs a checked address too.
	p.Tiers[2].Requires = []string{NeedBVN, NeedNIN, NeedAddress}
	if err := p.Validate(); err != nil {
		t.Fatal(err)
	}
	if got := p.tierFor(true, true, false); got != 2 {
		t.Errorf("without address = %d", got)
	}
	if got := p.tierFor(true, true, true); got != 3 {
		t.Errorf("with address = %d", got)
	}
	p.Tiers[0].Requires = []string{NeedID}
	if p.Validate() == nil {
		t.Error("tier 1 requiring an ID should be refused")
	}
}
