import EtnaWitnesses.Accountability
import EtnaWitnesses.Bridge
import EtnaWitnesses.CutEncoding
import EtnaWitnesses.Funds
import EtnaWitnesses.L2Staking
import EtnaWitnesses.L2StakingProtocol
import EtnaWitnesses.Land
import EtnaWitnesses.LandingSegment
import EtnaWitnesses.NodeRun
import EtnaWitnesses.PerBlockCommittee
import EtnaWitnesses.PerBlockGuest
import EtnaWitnesses.Settlement
import EtnaWitnesses.SignalService
import EtnaWitnesses.ValidatorState

/-! Concrete runs, boundary cases and counterexamples that the kernel checks. They show that the
premises of the theorems can hold together and that the guards in the model reject what they
should. -/
