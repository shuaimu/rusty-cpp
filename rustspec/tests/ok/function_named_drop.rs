struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

fn drop(d: D) {
    println!("{}", 7);
}

fn main() {
    drop(D { id: 1 });
    println!("{}", 0);
}
