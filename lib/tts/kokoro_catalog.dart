import 'engine.dart';

/// Kokoro v1.0's voices with names and audiobook-oriented style tags, plus
/// curated blends (Kokoro mixes voices with "a(2)+b(1)" weights). Used for
/// Kikiyomu and for custom Kokoro-FastAPI servers; the list a server
/// actually offers decides what is shown.
class KokoroPreset {
  const KokoroPreset(this.id, this.name, this.lang, this.accent, this.gender, this.tags, {this.blend = false, this.description});
  final String id;
  final String name;
  final String lang;
  final String accent;
  final String gender; // f | m | n (a neutral mix)
  final List<String> tags;
  final bool blend;
  final String? description;

  Voice toVoice() => Voice(
        id: id,
        name: name,
        lang: lang,
        gender: gender,
        accent: accent,
        tags: tags,
        blend: blend,
        description: description,
      );

  /// Voices a blend is made of ("af_heart(2)+af_bella(1)" -> af_heart, af_bella).
  List<String> get parts => id.split('+').map((s) => s.replaceAll(RegExp(r'\(.*\)'), '').trim()).toList();
}

/// Style tags used across providers.
const kStyleTags = ['Warm', 'Narrator', 'Dramatic', 'Non-Fiction', 'Deep', 'Crisp', 'Calm', 'Bright', 'Classic', 'Youthful'];

const kKokoroVoices = <KokoroPreset>[
  // American English
  KokoroPreset('af_heart', 'Heart', 'en', 'US', 'f', ['Warm', 'Narrator'], description: 'The best-rated Kokoro voice; natural for most fiction'),
  KokoroPreset('af_bella', 'Bella', 'en', 'US', 'f', ['Warm', 'Dramatic']),
  KokoroPreset('af_nicole', 'Nicole', 'en', 'US', 'f', ['Calm'], description: 'Soft, close, almost whispered'),
  KokoroPreset('af_sarah', 'Sarah', 'en', 'US', 'f', ['Crisp', 'Non-Fiction']),
  KokoroPreset('af_nova', 'Nova', 'en', 'US', 'f', ['Crisp', 'Bright']),
  KokoroPreset('af_sky', 'Sky', 'en', 'US', 'f', ['Bright', 'Youthful']),
  KokoroPreset('af_aoede', 'Aoede', 'en', 'US', 'f', ['Calm']),
  KokoroPreset('af_kore', 'Kore', 'en', 'US', 'f', ['Crisp']),
  KokoroPreset('af_alloy', 'Alloy', 'en', 'US', 'f', ['Non-Fiction']),
  KokoroPreset('af_jessica', 'Jessica', 'en', 'US', 'f', ['Bright']),
  KokoroPreset('af_river', 'River', 'en', 'US', 'f', ['Calm']),
  KokoroPreset('am_michael', 'Michael', 'en', 'US', 'm', ['Warm', 'Narrator']),
  KokoroPreset('am_fenrir', 'Fenrir', 'en', 'US', 'm', ['Deep', 'Dramatic']),
  KokoroPreset('am_onyx', 'Onyx', 'en', 'US', 'm', ['Deep']),
  KokoroPreset('am_adam', 'Adam', 'en', 'US', 'm', ['Deep']),
  KokoroPreset('am_eric', 'Eric', 'en', 'US', 'm', ['Non-Fiction', 'Crisp']),
  KokoroPreset('am_echo', 'Echo', 'en', 'US', 'm', ['Crisp']),
  KokoroPreset('am_liam', 'Liam', 'en', 'US', 'm', ['Youthful']),
  KokoroPreset('am_puck', 'Puck', 'en', 'US', 'm', ['Dramatic', 'Bright']),
  KokoroPreset('am_santa', 'Santa', 'en', 'US', 'm', ['Warm'], description: 'Novelty voice'),
  // British English
  KokoroPreset('bf_emma', 'Emma', 'en', 'UK', 'f', ['Warm', 'Narrator']),
  KokoroPreset('bf_isabella', 'Isabella', 'en', 'UK', 'f', ['Crisp', 'Classic']),
  KokoroPreset('bf_alice', 'Alice', 'en', 'UK', 'f', ['Crisp']),
  KokoroPreset('bf_lily', 'Lily', 'en', 'UK', 'f', ['Bright', 'Youthful']),
  KokoroPreset('bm_george', 'George', 'en', 'UK', 'm', ['Deep', 'Classic', 'Narrator']),
  KokoroPreset('bm_fable', 'Fable', 'en', 'UK', 'm', ['Dramatic', 'Narrator']),
  KokoroPreset('bm_lewis', 'Lewis', 'en', 'UK', 'm', ['Warm', 'Classic']),
  KokoroPreset('bm_daniel', 'Daniel', 'en', 'UK', 'm', ['Calm', 'Non-Fiction']),
  // Japanese
  KokoroPreset('jf_alpha', 'Alpha', 'ja', 'Japan', 'f', ['Narrator', 'Crisp']),
  KokoroPreset('jf_gongitsune', 'Gongitsune', 'ja', 'Japan', 'f', ['Warm', 'Classic']),
  KokoroPreset('jf_nezumi', 'Nezumi', 'ja', 'Japan', 'f', ['Bright', 'Youthful']),
  KokoroPreset('jf_tebukuro', 'Tebukuro', 'ja', 'Japan', 'f', ['Calm']),
  KokoroPreset('jm_kumo', 'Kumo', 'ja', 'Japan', 'm', ['Deep', 'Narrator']),
  // Mandarin Chinese
  KokoroPreset('zf_xiaobei', 'Xiaobei', 'zh', 'Mandarin', 'f', ['Narrator', 'Warm']),
  KokoroPreset('zf_xiaoni', 'Xiaoni', 'zh', 'Mandarin', 'f', ['Bright']),
  KokoroPreset('zf_xiaoxiao', 'Xiaoxiao', 'zh', 'Mandarin', 'f', ['Crisp']),
  KokoroPreset('zf_xiaoyi', 'Xiaoyi', 'zh', 'Mandarin', 'f', ['Calm']),
  KokoroPreset('zm_yunjian', 'Yunjian', 'zh', 'Mandarin', 'm', ['Deep', 'Dramatic']),
  KokoroPreset('zm_yunxi', 'Yunxi', 'zh', 'Mandarin', 'm', ['Youthful']),
  KokoroPreset('zm_yunxia', 'Yunxia', 'zh', 'Mandarin', 'm', ['Bright']),
  KokoroPreset('zm_yunyang', 'Yunyang', 'zh', 'Mandarin', 'm', ['Non-Fiction', 'Narrator']),
  // Spanish
  KokoroPreset('ef_dora', 'Dora', 'es', 'Spain', 'f', ['Warm', 'Narrator']),
  KokoroPreset('em_alex', 'Alex', 'es', 'Spain', 'm', ['Crisp']),
  KokoroPreset('em_santa', 'Santa', 'es', 'Spain', 'm', ['Warm'], description: 'Novelty voice'),
  // French
  KokoroPreset('ff_siwis', 'Siwis', 'fr', 'France', 'f', ['Narrator', 'Crisp']),
  // Hindi
  KokoroPreset('hf_alpha', 'Alpha', 'hi', 'India', 'f', ['Narrator']),
  KokoroPreset('hf_beta', 'Beta', 'hi', 'India', 'f', ['Warm']),
  KokoroPreset('hm_omega', 'Omega', 'hi', 'India', 'm', ['Deep']),
  KokoroPreset('hm_psi', 'Psi', 'hi', 'India', 'm', ['Crisp']),
  // Italian
  KokoroPreset('if_sara', 'Sara', 'it', 'Italy', 'f', ['Warm', 'Narrator']),
  KokoroPreset('im_nicola', 'Nicola', 'it', 'Italy', 'm', ['Crisp']),
  // Brazilian Portuguese
  KokoroPreset('pf_dora', 'Dora', 'pt', 'Brazil', 'f', ['Warm', 'Narrator']),
  KokoroPreset('pm_alex', 'Alex', 'pt', 'Brazil', 'm', ['Crisp']),
  KokoroPreset('pm_santa', 'Santa', 'pt', 'Brazil', 'm', ['Warm'], description: 'Novelty voice'),
];

/// Curated mixes for audiobooks. Weights in brackets.
const kKokoroBlends = <KokoroPreset>[
  KokoroPreset('af_heart(2)+af_bella(1)', 'Warm Fiction', 'en', 'US', 'f', ['Warm', 'Narrator'], blend: true,
      description: 'Heart with a little of Bella: warm, expressive storytelling'),
  KokoroPreset('af_heart(1)+af_nicole(1)', 'Soft Romance', 'en', 'US', 'f', ['Warm', 'Calm'], blend: true,
      description: 'Gentle and close; good for romance and cozy reads'),
  KokoroPreset('af_bella(2)+af_sky(1)', 'Bright YA', 'en', 'US', 'f', ['Bright', 'Youthful'], blend: true,
      description: 'Lively, younger narrator for YA and light novels'),
  KokoroPreset('af_sarah(2)+af_nova(1)', 'Clear Non-Fiction', 'en', 'US', 'f', ['Crisp', 'Non-Fiction'], blend: true,
      description: 'Even and articulate for essays, history and how-to'),
  KokoroPreset('am_michael(2)+am_onyx(1)', 'Deep Thriller', 'en', 'US', 'm', ['Deep', 'Dramatic'], blend: true,
      description: 'Low and steady with weight; thrillers and crime'),
  KokoroPreset('am_fenrir(1)+am_michael(1)', 'Epic Fantasy', 'en', 'US', 'm', ['Dramatic', 'Narrator'], blend: true,
      description: 'Big, dramatic narrator for fantasy and adventure'),
  KokoroPreset('am_eric(1)+am_echo(1)', 'Business Briefing', 'en', 'US', 'm', ['Non-Fiction', 'Crisp'], blend: true,
      description: 'Clean and neutral for non-fiction'),
  KokoroPreset('bm_george(1)+bm_lewis(1)', 'Classic Literature', 'en', 'UK', 'm', ['Classic', 'Narrator', 'Deep'], blend: true,
      description: 'British gentleman narrator for the classics'),
  KokoroPreset('bm_fable(2)+bm_george(1)', 'British Storyteller', 'en', 'UK', 'm', ['Dramatic', 'Narrator'], blend: true,
      description: 'Theatrical British reader for fairy tales and fantasy'),
  KokoroPreset('bf_emma(2)+bf_isabella(1)', 'British Narrator', 'en', 'UK', 'f', ['Warm', 'Classic'], blend: true,
      description: 'Warm British reader for literary fiction'),
  KokoroPreset('bf_alice(1)+bf_emma(1)', 'Cozy Mystery', 'en', 'UK', 'f', ['Crisp', 'Warm'], blend: true,
      description: 'Bright British voice for cozy mysteries'),
  KokoroPreset('jf_alpha(2)+jf_nezumi(1)', 'Light Novel', 'ja', 'Japan', 'f', ['Bright', 'Narrator'], blend: true,
      description: 'ライトノベル向けの明るい語り'),
  KokoroPreset('jf_gongitsune(1)+jf_tebukuro(1)', 'Gentle Tales', 'ja', 'Japan', 'f', ['Calm', 'Classic'], blend: true,
      description: '童話や文学向けの穏やかな語り'),
  KokoroPreset('zf_xiaobei(1)+zf_xiaoxiao(1)', 'Mandarin Narrator', 'zh', 'Mandarin', 'f', ['Narrator', 'Warm'], blend: true,
      description: '适合小说的温暖女声'),
  KokoroPreset('zm_yunjian(1)+zm_yunyang(1)', 'Mandarin Epic', 'zh', 'Mandarin', 'm', ['Deep', 'Dramatic'], blend: true,
      description: '适合武侠和玄幻的浑厚男声'),

  // ----- More English: American women
  KokoroPreset('af_heart(3)+af_sarah(1)', 'Literary Fiction', 'en', 'US', 'f', ['Warm', 'Narrator'], blend: true,
      description: 'Warm but measured; book-club novels and memoirs'),
  KokoroPreset('af_heart(2)+af_nova(1)', 'Modern Narrator', 'en', 'US', 'f', ['Warm', 'Crisp'], blend: true,
      description: 'Contemporary fiction with a clear, modern edge'),
  KokoroPreset('af_heart(2)+af_kore(1)', 'Everyday Storyteller', 'en', 'US', 'f', ['Narrator'], blend: true,
      description: 'Balanced all-rounder for any genre'),
  KokoroPreset('af_bella(2)+af_nicole(1)', 'Romance Lead', 'en', 'US', 'f', ['Warm', 'Dramatic'], blend: true,
      description: 'Expressive and intimate for romance'),
  KokoroPreset('af_bella(1)+af_jessica(1)', 'Rom-Com', 'en', 'US', 'f', ['Bright', 'Dramatic'], blend: true,
      description: 'Playful and quick for light, funny books'),
  KokoroPreset('af_nicole(2)+af_heart(1)', 'Bedtime Stories', 'en', 'US', 'f', ['Calm', 'Warm'], blend: true,
      description: 'Soft and slow; good for falling asleep to'),
  KokoroPreset('af_sky(2)+af_jessica(1)', 'Teen Narrator', 'en', 'US', 'f', ['Youthful', 'Bright'], blend: true,
      description: 'First-person YA and coming-of-age stories'),
  KokoroPreset('af_aoede(1)+af_river(1)', 'Mindful', 'en', 'US', 'f', ['Calm'], blend: true,
      description: 'Unhurried; self-help, wellbeing and poetry'),
  KokoroPreset('af_kore(2)+af_alloy(1)', 'Documentary', 'en', 'US', 'f', ['Non-Fiction', 'Crisp'], blend: true,
      description: 'Clear explainer voice for science and history'),
  KokoroPreset('af_sarah(1)+af_alloy(1)', 'Textbook', 'en', 'US', 'f', ['Non-Fiction', 'Calm'], blend: true,
      description: 'Neutral and steady for study material'),
  KokoroPreset('af_nova(2)+af_kore(1)', 'Sci-Fi Narrator', 'en', 'US', 'f', ['Crisp', 'Bright'], blend: true,
      description: 'Cool and precise for science fiction'),
  KokoroPreset('af_river(2)+af_heart(1)', 'Quiet Literary', 'en', 'US', 'f', ['Calm', 'Warm'], blend: true,
      description: 'Reflective voice for literary and slow-burn books'),
  KokoroPreset('af_jessica(2)+af_sky(1)', 'Middle Grade', 'en', 'US', 'f', ['Bright', 'Youthful'], blend: true,
      description: 'Cheerful reader for children\'s books'),

  // ----- More English: American men
  KokoroPreset('am_michael(3)+am_eric(1)', 'Classic Narrator', 'en', 'US', 'm', ['Narrator', 'Warm'], blend: true,
      description: 'Traditional audiobook narrator, good for anything'),
  KokoroPreset('am_onyx(2)+am_adam(1)', 'Noir Detective', 'en', 'US', 'm', ['Deep', 'Dramatic'], blend: true,
      description: 'Gravelly and low for hard-boiled crime'),
  KokoroPreset('am_fenrir(2)+am_onyx(1)', 'Dark Fantasy', 'en', 'US', 'm', ['Deep', 'Dramatic'], blend: true,
      description: 'Heavy and ominous for grimdark and horror'),
  KokoroPreset('am_adam(1)+am_michael(1)', 'Biography', 'en', 'US', 'm', ['Deep', 'Non-Fiction'], blend: true,
      description: 'Authoritative for biographies and memoirs'),
  KokoroPreset('am_liam(2)+am_echo(1)', 'Young Hero', 'en', 'US', 'm', ['Youthful'], blend: true,
      description: 'Younger male lead for YA adventure'),
  KokoroPreset('am_puck(2)+am_liam(1)', 'Comic Adventure', 'en', 'US', 'm', ['Bright', 'Dramatic'], blend: true,
      description: 'Lively and mischievous for comedy and LitRPG'),
  KokoroPreset('am_echo(2)+am_eric(1)', 'Tech & Science', 'en', 'US', 'm', ['Non-Fiction', 'Crisp'], blend: true,
      description: 'Clear and even for technical and popular science'),
  KokoroPreset('am_michael(2)+am_fenrir(1)', 'Action Thriller', 'en', 'US', 'm', ['Dramatic', 'Narrator'], blend: true,
      description: 'Driving pace for thrillers and military fiction'),
  KokoroPreset('am_onyx(1)+am_eric(1)', 'History Narrator', 'en', 'US', 'm', ['Deep', 'Non-Fiction'], blend: true,
      description: 'Deep and steady for history books'),
  KokoroPreset('am_michael(2)+am_santa(1)', 'Grandpa Storyteller', 'en', 'US', 'm', ['Warm', 'Calm'], blend: true,
      description: 'Kindly older voice for fables and classics'),
  KokoroPreset('am_eric(2)+am_adam(1)', 'Business & Self-Help', 'en', 'US', 'm', ['Non-Fiction', 'Crisp'], blend: true,
      description: 'Confident coach voice for business books'),

  // ----- More English: British
  KokoroPreset('bf_emma(1)+bf_lily(1)', 'Regency Romance', 'en', 'UK', 'f', ['Warm', 'Classic'], blend: true,
      description: 'Graceful British reader for Austen and historical romance'),
  KokoroPreset('bf_isabella(2)+bf_alice(1)', 'Period Drama', 'en', 'UK', 'f', ['Classic', 'Crisp'], blend: true,
      description: 'Poised and articulate for historical fiction'),
  KokoroPreset('bf_lily(2)+bf_emma(1)', 'British YA', 'en', 'UK', 'f', ['Youthful', 'Bright'], blend: true,
      description: 'Young British voice for school stories and fantasy'),
  KokoroPreset('bf_emma(3)+bf_alice(1)', 'Gentle British', 'en', 'UK', 'f', ['Calm', 'Warm'], blend: true,
      description: 'Soft British reader for cozy books'),
  KokoroPreset('bm_george(2)+bm_daniel(1)', 'British Documentary', 'en', 'UK', 'm', ['Non-Fiction', 'Deep'], blend: true,
      description: 'Nature-documentary gravitas for non-fiction'),
  KokoroPreset('bm_lewis(2)+bm_fable(1)', 'Victorian Gothic', 'en', 'UK', 'm', ['Dramatic', 'Classic'], blend: true,
      description: 'Atmospheric reader for Gothic and ghost stories'),
  KokoroPreset('bm_daniel(2)+bm_lewis(1)', 'British Essayist', 'en', 'UK', 'm', ['Calm', 'Non-Fiction'], blend: true,
      description: 'Thoughtful and dry for essays and philosophy'),
  KokoroPreset('bm_fable(1)+bm_daniel(1)', 'Fairy-Tale Teller', 'en', 'UK', 'm', ['Dramatic', 'Warm'], blend: true,
      description: 'Animated storyteller for fairy tales and fables'),
  KokoroPreset('bm_george(3)+bm_fable(1)', 'Epic Saga', 'en', 'UK', 'm', ['Deep', 'Narrator'], blend: true,
      description: 'Grand British narrator for epic fantasy'),

  // ----- English: neutral mixes (between a female and a male voice)
  KokoroPreset('af_heart(1)+am_michael(1)', 'Neutral Narrator', 'en', 'US', 'n', ['Narrator', 'Calm'], blend: true,
      description: 'Androgynous, even reader; suits any point of view'),
  KokoroPreset('bf_emma(1)+bm_george(1)', 'Neutral British', 'en', 'UK', 'n', ['Narrator', 'Classic'], blend: true,
      description: 'Balanced British reader for literary fiction'),
  KokoroPreset('af_sarah(1)+am_eric(1)', 'Neutral Non-Fiction', 'en', 'US', 'n', ['Non-Fiction', 'Crisp'], blend: true,
      description: 'Plain and clear for study and reference'),

  // ----- Japanese
  KokoroPreset('jf_nezumi(2)+jf_tebukuro(1)', 'Cheerful Heroine', 'ja', 'Japan', 'f', ['Bright', 'Youthful'], blend: true,
      description: '元気なヒロイン向け'),
  KokoroPreset('jf_alpha(2)+jf_gongitsune(1)', 'Literary Japanese', 'ja', 'Japan', 'f', ['Narrator', 'Classic'], blend: true,
      description: '文芸作品向けの落ち着いた語り'),
  KokoroPreset('jf_tebukuro(2)+jf_alpha(1)', 'Calm Reader', 'ja', 'Japan', 'f', ['Calm'], blend: true,
      description: '穏やかでゆったりした朗読'),
  KokoroPreset('jm_kumo(1)+jf_alpha(1)', 'Neutral Japanese', 'ja', 'Japan', 'n', ['Narrator'], blend: true,
      description: '中性的で聞きやすい語り'),
  KokoroPreset('jm_kumo(3)+jf_alpha(1)', 'Deep Narrator', 'ja', 'Japan', 'm', ['Deep', 'Narrator'], blend: true,
      description: '低く落ち着いた男性の語り'),
  KokoroPreset('jm_kumo(2)+jf_tebukuro(1)', 'Quiet Man', 'ja', 'Japan', 'm', ['Calm', 'Deep'], blend: true,
      description: '静かで穏やかな男性の朗読'),
  KokoroPreset('jm_kumo(2)+jf_gongitsune(1)', 'Classic Storyteller', 'ja', 'Japan', 'm', ['Classic', 'Warm'], blend: true,
      description: '昔話や文学作品向けの温かい語り'),
  KokoroPreset('jf_gongitsune(2)+jf_nezumi(1)', 'Fairy Tale', 'ja', 'Japan', 'f', ['Warm', 'Youthful'], blend: true,
      description: '童話や絵本向けのやさしい語り'),
  KokoroPreset('jf_alpha(1)+jf_tebukuro(1)', 'Evening Reader', 'ja', 'Japan', 'f', ['Calm', 'Narrator'], blend: true,
      description: '夜にゆっくり聞きたい朗読'),
  KokoroPreset('jf_alpha(3)+jf_tebukuro(1)', 'Clear Non-Fiction', 'ja', 'Japan', 'f', ['Crisp', 'Non-Fiction'], blend: true,
      description: '解説やノンフィクション向けの明瞭な語り'),
  KokoroPreset('jf_nezumi(1)+jf_alpha(1)', 'Slice of Life', 'ja', 'Japan', 'f', ['Bright', 'Narrator'], blend: true,
      description: '日常系や青春ものに合う軽やかな語り'),
  KokoroPreset('jf_tebukuro(3)+jf_gongitsune(1)', 'Bedtime Reader', 'ja', 'Japan', 'f', ['Calm', 'Warm'], blend: true,
      description: '眠る前のやわらかな朗読'),
  KokoroPreset('jf_gongitsune(1)+jm_kumo(1)', 'Soft Neutral', 'ja', 'Japan', 'n', ['Warm', 'Narrator'], blend: true,
      description: 'やわらかく中性的な語り'),

  // ----- Mandarin
  KokoroPreset('zf_xiaoni(1)+zf_xiaoyi(1)', 'Gentle Romance', 'zh', 'Mandarin', 'f', ['Calm', 'Warm'], blend: true,
      description: '温柔的言情女声'),
  KokoroPreset('zf_xiaoxiao(2)+zf_xiaoni(1)', 'Bright Narrator', 'zh', 'Mandarin', 'f', ['Bright', 'Narrator'], blend: true,
      description: '明快清晰的女声'),
  KokoroPreset('zm_yunxi(2)+zm_yunxia(1)', 'Young Hero', 'zh', 'Mandarin', 'm', ['Youthful'], blend: true,
      description: '少年主角的声音'),
  KokoroPreset('zm_yunyang(2)+zm_yunjian(1)', 'News & Non-Fiction', 'zh', 'Mandarin', 'm', ['Non-Fiction', 'Crisp'], blend: true,
      description: '适合纪实和科普的播音腔'),
  KokoroPreset('zm_yunjian(2)+zm_yunxi(1)', 'Wuxia Hero', 'zh', 'Mandarin', 'm', ['Dramatic', 'Deep'], blend: true,
      description: '武侠小说的侠客之声'),

  // ----- Spanish
  KokoroPreset('em_alex(2)+em_santa(1)', 'Narrador Cálido', 'es', 'Spain', 'm', ['Warm', 'Narrator'], blend: true,
      description: 'Voz masculina cálida para novela'),
  KokoroPreset('ef_dora(2)+em_alex(1)', 'Narración Neutra', 'es', 'Spain', 'n', ['Narrator', 'Calm'], blend: true,
      description: 'Voz equilibrada para cualquier género'),

  // ----- Hindi
  KokoroPreset('hf_alpha(1)+hf_beta(1)', 'Kahani', 'hi', 'India', 'f', ['Warm', 'Narrator'], blend: true,
      description: 'कहानियों के लिए गर्मजोशी भरी आवाज़'),
  KokoroPreset('hf_beta(2)+hf_alpha(1)', 'Soft Hindi', 'hi', 'India', 'f', ['Calm'], blend: true,
      description: 'शांत और कोमल आवाज़'),
  KokoroPreset('hm_omega(2)+hm_psi(1)', 'Deep Hindi', 'hi', 'India', 'm', ['Deep', 'Dramatic'], blend: true,
      description: 'गहरी, नाटकीय आवाज़'),

  // ----- Italian
  KokoroPreset('if_sara(2)+im_nicola(1)', 'Narrazione Italiana', 'it', 'Italy', 'n', ['Narrator', 'Warm'], blend: true,
      description: 'Voce equilibrata per romanzi'),

  // ----- Portuguese
  KokoroPreset('pm_alex(2)+pm_santa(1)', 'Narrador Caloroso', 'pt', 'Brazil', 'm', ['Warm', 'Narrator'], blend: true,
      description: 'Voz masculina calorosa para romances'),
  KokoroPreset('pf_dora(2)+pm_alex(1)', 'Narração Neutra', 'pt', 'Brazil', 'n', ['Narrator', 'Calm'], blend: true,
      description: 'Voz equilibrada para qualquer gênero'),
];

/// Ready-made voice profiles added once for every user, so the Generate
/// sheet offers real choices right away: (voice id, language).
const kStarterProfiles = <(String, String)>[
  ('af_heart(2)+af_bella(1)', 'en'),
  ('am_michael(3)+am_eric(1)', 'en'),
  ('am_michael(2)+am_onyx(1)', 'en'),
  ('bf_emma(2)+bf_isabella(1)', 'en'),
  ('bm_george(1)+bm_lewis(1)', 'en'),
  ('af_sarah(2)+af_nova(1)', 'en'),
  ('af_nicole(2)+af_heart(1)', 'en'),
  ('am_fenrir(1)+am_michael(1)', 'en'),
  ('af_heart(1)+am_michael(1)', 'en'),
  ('jf_alpha(2)+jf_nezumi(1)', 'ja'),
  ('jm_kumo', 'ja'),
  ('jm_kumo(3)+jf_alpha(1)', 'ja'),
  ('jf_gongitsune(2)+jf_nezumi(1)', 'ja'),
  ('jf_tebukuro(3)+jf_gongitsune(1)', 'ja'),
  ('jf_alpha(3)+jf_tebukuro(1)', 'ja'),
  ('jf_gongitsune', 'ja'),
  ('jf_nezumi', 'ja'),
  ('jf_tebukuro', 'ja'),
  ('zm_yunjian(1)+zm_yunyang(1)', 'zh'),
  ('zf_xiaobei(1)+zf_xiaoxiao(1)', 'zh'),
  ('em_alex', 'es'),
  ('hm_omega', 'hi'),
  ('im_nicola', 'it'),
  ('pm_alex', 'pt'),
];

/// Default Kokoro voice per language.
const kKokoroDefaultVoice = {
  'en': 'af_heart',
  'ja': 'jf_alpha',
  'zh': 'zf_xiaobei',
  'es': 'ef_dora',
  'fr': 'ff_siwis',
  'it': 'if_sara',
  'pt': 'pf_dora',
  'hi': 'hf_alpha',
};

final Map<String, KokoroPreset> _byId = {for (final v in [...kKokoroVoices, ...kKokoroBlends]) v.id: v};

KokoroPreset? kokoroPreset(String id) => _byId[id];

/// The catalog as voices, limited to what the server offers ([available]:
/// its /voices list; null = assume everything). Blends are kept when every
/// part is available. Voices the server has that the catalog does not know
/// are added at the end with a generated name.
List<Voice> kokoroCatalogVoices(Iterable<String>? available, {String Function(String id)? nameOf, String Function(String id)? langOf}) {
  final have = available?.toSet();
  bool ok(KokoroPreset p) => have == null || p.parts.every(have.contains);
  final out = <Voice>[
    for (final p in kKokoroBlends)
      if (ok(p)) p.toVoice(),
    for (final p in kKokoroVoices)
      if (ok(p)) p.toVoice(),
  ];
  if (have != null && nameOf != null && langOf != null) {
    for (final id in have) {
      if (_byId.containsKey(id)) continue;
      out.add(Voice(id: id, name: nameOf(id), lang: langOf(id), gender: id.length > 1 ? id[1] : null));
    }
  }
  return out;
}
