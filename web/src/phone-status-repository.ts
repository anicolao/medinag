import { addDoc, collection, limit, onSnapshot, orderBy, query, serverTimestamp,
  type DocumentData, type Firestore } from 'firebase/firestore';

export interface PhoneRecord { id: string; data: DocumentData }
export interface PhoneSnapshot { phones: PhoneRecord[]; pings: PhoneRecord[] }
export interface PhoneStatusRepository {
  subscribe(listener: (value: PhoneSnapshot) => void, error: (error: Error) => void): () => void;
  ping(patientUid: string, deviceId: string): Promise<void>;
}
export class FirestorePhoneStatusRepository implements PhoneStatusRepository {
  constructor(private readonly database: Firestore, private readonly administratorId: string) {}
  subscribe(listener: (value: PhoneSnapshot) => void, error: (error: Error) => void): () => void {
    const value: PhoneSnapshot = { phones: [], pings: [] };
    const subscribe = (name: 'phoneStatus' | 'phonePings', key: keyof PhoneSnapshot): (() => void) =>
      onSnapshot(query(collection(this.database, 'administrators', this.administratorId, name),
        ...(name === 'phonePings' ? [orderBy('requestedAt', 'desc'), limit(20)] : [])), snapshot => {
        value[key] = snapshot.docs.map(doc => ({ id: doc.id, data: doc.data() }));
        listener({ ...value });
      }, error);
    const stops = [subscribe('phoneStatus', 'phones'), subscribe('phonePings', 'pings')];
    return () => stops.forEach(stop => stop());
  }
  async ping(patientUid: string, deviceId: string): Promise<void> {
    await addDoc(collection(this.database, 'administrators', this.administratorId, 'phonePings'), {
      patientUid, deviceId, requestedAt: serverTimestamp(), reason: 'manual'
    });
  }
}
