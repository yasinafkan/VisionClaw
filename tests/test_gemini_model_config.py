from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[1]
OLD_MODEL = "gemini-2.5-flash-native-audio-preview-12-2025"
NEW_MODEL = "gemini-3.8-live"


class GeminiModelConfigTest(unittest.TestCase):
    def test_agent_model_is_current(self):
        main = (ROOT / "agent" / "main.py").read_text()
        fly = (ROOT / "agent" / "fly.toml").read_text()

        self.assertIn(NEW_MODEL, main)
        self.assertIn(NEW_MODEL, fly)
        self.assertNotIn(OLD_MODEL, main)
        self.assertNotIn(OLD_MODEL, fly)


if __name__ == "__main__":
    unittest.main()
