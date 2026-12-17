struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", 99);
    }
}

fn main() {
    let d = D { id: 1 };
}
